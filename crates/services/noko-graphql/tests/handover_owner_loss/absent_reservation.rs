use super::*;
use noko_session::StoreError;
use noko_sqlitex::turso::params;
use std::{sync::mpsc, time::Duration};

#[test]
fn absent_reservation_excludes_registration_through_commit_and_rollback() {
    for fail in [false, true] {
        let root = fixture::test_root();
        let store = Arc::new(fixture::fixture(&root));
        let host = Arc::new(
            RuntimeHandoverHost::new(
                vec![HandoverPrincipalPolicy {
                    principal_id: "actor".into(),
                    tasks: ["absent".to_owned()].into_iter().collect(),
                    placement: HandoverPlacement {
                        host_id: "host".into(),
                        traits: vec![],
                        backend: None,
                        model: None,
                    },
                }],
                NonZeroUsize::new(2).unwrap(),
                NonZeroUsize::new(1_000_000).unwrap(),
            )
            .unwrap(),
        );
        let binding = HandoverRuntimeBinding {
            task_id: "absent".into(),
            attempt_id: "attempt".into(),
            session_id: "session".into(),
            host_id: "host".into(),
            fence: 1,
        };
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let callback_host = host.clone();
        let callback_store = store.clone();
        let callback_root = root.clone();
        let (completed_tx, completed_rx) = mpsc::channel();
        let callback = std::thread::spawn(move || {
            let result = callback_host.request_with_delivery(
                &fixture::actor(),
                "absent",
                &callback_root,
                &mut |expected| {
                    assert!(expected.is_none());
                    callback_store
                        .immediate_transaction(|tx| {
                            tx.connection()
                                .execute(
                                    "INSERT INTO work_intents VALUES('reservation-test','{}')",
                                    [],
                                )
                                .unwrap();
                            entered_tx.send(()).unwrap();
                            release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                            if fail {
                                return Err(StoreError::Backend("forced rollback".into()));
                            }
                            Ok(())
                        })
                        .map_err(|_| HandoverErrorCode::Internal)?;
                    Ok(None)
                },
            );
            assert!(completed_tx.send(result).is_ok());
        });
        entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        let (contended_tx, contended_rx) = mpsc::channel();
        host.observe_next_registration_contention("absent".into(), move || {
            contended_tx.send(()).unwrap()
        })
        .unwrap();
        let (registered_tx, registered_rx) = mpsc::channel();
        let registration_host = host.clone();
        let registration_binding = binding.clone();
        let registration = std::thread::spawn(move || {
            assert!(
                registered_tx
                    .send(registration_host.register(registration_binding))
                    .is_ok()
            );
        });
        contended_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        assert!(
            registered_rx
                .recv_timeout(Duration::from_millis(100))
                .is_err()
        );
        release_tx.send(()).unwrap();
        let result = completed_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        callback.join().unwrap();
        assert_eq!(result.is_err(), fail);
        let capability = registered_rx
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        registration.join().unwrap();
        let count = store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row(
                        "SELECT count(*) FROM work_intents WHERE id='reservation-test'",
                        [],
                        |row| row.get::<_, i64>(0),
                    )
                    .unwrap())
            })
            .unwrap();
        assert_eq!(count, i64::from(!fail));
        host.retire(&binding).unwrap();
        drop(capability);
        let next = HandoverRuntimeBinding {
            fence: 2,
            ..binding
        };
        assert!(host.register(next).is_ok());
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}

struct ReportClock {
    entered: std::sync::Mutex<Option<mpsc::Sender<()>>>,
    release: std::sync::Mutex<mpsc::Receiver<()>>,
}
impl noko_clock::Clock for ReportClock {
    fn now(&self) -> noko_clock::InstantUtc {
        if let Some(sender) = self.entered.lock().unwrap().take() {
            sender.send(()).unwrap();
            self.release
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .unwrap();
        }
        "2026-12-01T04:00:02Z".parse().unwrap()
    }
    fn sleep(
        &self,
        _: Duration,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
    fn sleep_until(
        &self,
        _: noko_clock::InstantUtc,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
        Box::pin(std::future::pending())
    }
}

// This deadline belongs to the parent process, outside the scenario's Tokio runtime.
// A stuck spawn_blocking worker therefore cannot prevent the parent from failing.
const SCENARIO_TEST: &str =
    "absent_reservation::unrelated_real_report_does_not_deadlock_absent_reconciliation";
const CHILD_MODE: &str = "NOKO_ABSENT_RESERVATION_CHILD";
const STALL_MARKER: &str = "NOKO_ABSENT_STALL_MARKER";

#[derive(Debug)]
enum SupervisedExit {
    Exited(std::process::ExitStatus),
    TimedOut(std::process::ExitStatus),
}

fn supervise_scenario(
    mode: &str,
    deadline: Duration,
    marker: Option<&std::path::Path>,
) -> (SupervisedExit, Duration) {
    let started = std::time::Instant::now();
    let mut command = std::process::Command::new(std::env::current_exe().unwrap());
    command
        .args(["--exact", SCENARIO_TEST, "--nocapture"])
        .env(CHILD_MODE, mode);
    if let Some(marker) = marker {
        command.env(STALL_MARKER, marker);
    }
    let mut child = command.spawn().unwrap();
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            return (SupervisedExit::Exited(status), started.elapsed());
        }
        if started.elapsed() >= deadline {
            let killed = child.kill();
            let status = child.wait().unwrap(); // Reap even if the child exited during kill.
            return if killed.is_ok() {
                (SupervisedExit::TimedOut(status), started.elapsed())
            } else {
                (SupervisedExit::Exited(status), started.elapsed())
            };
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn supervisor_terminates_and_reaps_controlled_stall() {
    let marker = std::env::temp_dir().join(format!(
        "noko-controlled-stall-{}.marker",
        std::process::id()
    ));
    let (result, elapsed) = supervise_scenario("stall", Duration::from_secs(2), Some(&marker));
    assert!(marker.exists(), "child never reached the controlled stall");
    std::fs::remove_file(marker).unwrap();
    match result {
        SupervisedExit::TimedOut(status) => {
            assert!(!status.success());
            assert!(
                elapsed < Duration::from_secs(5),
                "cleanup exceeded bound: {elapsed:?}"
            );
            eprintln!(
                "controlled stall: timed out, killed and reaped in {elapsed:?}; status={status}"
            );
        }
        SupervisedExit::Exited(status) => panic!("stall exited before deadline: {status}"),
    }
}

#[test]
fn unrelated_real_report_does_not_deadlock_absent_reconciliation() {
    match std::env::var(CHILD_MODE).as_deref() {
        Ok("stall") => {
            std::fs::write(std::env::var_os(STALL_MARKER).unwrap(), b"stalled").unwrap();
            loop {
                std::thread::park();
            }
        }
        Ok("scenario") => {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(4)
                .enable_all()
                .build()
                .unwrap();
            runtime.block_on(real_report_scenario());
        }
        _ => {
            let (result, elapsed) = supervise_scenario("scenario", Duration::from_secs(30), None);
            match result {
                SupervisedExit::Exited(status) => {
                    assert!(status.success(), "scenario failed: {status}")
                }
                SupervisedExit::TimedOut(status) => panic!(
                    "scenario exceeded deadline and was killed and reaped after {elapsed:?}: {status}"
                ),
            }
        }
    }
}

async fn real_report_scenario() {
    use async_graphql::{EmptySubscription, Schema, Variables};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use noko_graphql::handover::{HandoverMutation, HandoverQuery};
    use noko_work::{
        attempt::Attempt,
        ids::{AttemptId, TaskId},
        task::Task,
        workstore::lease,
    };

    for fail in [false, true] {
        let root = fixture::test_root();
        let store = Arc::new(fixture::fixture(&root));
        let host = Arc::new(
            RuntimeHandoverHost::new(
                vec![HandoverPrincipalPolicy {
                    principal_id: "actor".into(),
                    tasks: ["task".to_owned(), "report-task".to_owned()]
                        .into_iter()
                        .collect(),
                    placement: HandoverPlacement {
                        host_id: "host".into(),
                        traits: vec!["screen".into()],
                        backend: None,
                        model: None,
                    },
                }],
                NonZeroUsize::new(3).unwrap(),
                NonZeroUsize::new(1_000_000).unwrap(),
            )
            .unwrap(),
        );
        let setup_provider = Arc::new(HostTaskHandoverProvider::new(
            root.clone(),
            store.clone(),
            host.clone(),
            Arc::new(FakeClock::new(fixture::now())),
            NonZeroUsize::new(2).unwrap(),
        ));
        let setup_schema = Schema::build(
            HandoverQuery(setup_provider.clone()),
            HandoverMutation(setup_provider),
            EmptySubscription,
        )
        .finish();
        let takeover = setup_schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId fence errors { code } } }").data(fixture::actor())).await.data.into_json().unwrap();
        let take = &takeover["takeoverTask"];
        assert_eq!(take["errors"], json!([]));
        let binding = HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: take["attemptId"].as_str().unwrap().into(),
            session_id: take["sessionId"].as_str().unwrap().into(),
            fence: take["fence"].as_u64().unwrap(),
            host_id: "host".into(),
        };
        let report_binding = HandoverRuntimeBinding {
            task_id: "report-task".into(),
            attempt_id: "report-attempt".into(),
            session_id: "report-session".into(),
            fence: binding.fence,
            host_id: "host".into(),
        };
        let credential = [7u8; 32];
        let report_snapshot = store.immediate_transaction(|tx| {
            launch::mark_node_started(tx, &binding.session_id, fixture::now()).unwrap();
            request::request(tx, request::RequestInput { request_id: "request", task_id: "task", reason: "handover", immediate: true, target: None, sinks: &[], requested_at: fixture::now() }).unwrap();
            tx.connection().execute("UPDATE work_leases SET expires_at=?1 WHERE session_id=?2", params!["2026-12-01T04:00:01+00:00", &binding.session_id]).unwrap();
            let task_json: String = tx.connection().query_row("SELECT payload_json FROM work_tasks WHERE id='task'", [], |r| r.get(0)).unwrap();
            let mut task: Task = serde_json::from_str(&task_json).unwrap();
            task.id = TaskId::new("report-task").unwrap();
            let attempt_json: String = tx.connection().query_row("SELECT payload_json FROM work_attempts WHERE attempt_id=?1", params![&binding.attempt_id], |r| r.get(0)).unwrap();
            let mut attempt: Attempt = serde_json::from_str(&attempt_json).unwrap();
            attempt.id = AttemptId::new("report-attempt").unwrap();
            attempt.task_id = task.id.clone();
            attempt.session_id = "report-session".into();
            tx.connection().execute("INSERT INTO work_tasks SELECT 'report-task',intent_id,version,fence,state,?1 FROM work_tasks WHERE id='task'", params![serde_json::to_string(&task).unwrap()]).unwrap();
            tx.connection().execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) SELECT 'report-session','report-attempt','report-task',state,generation,launch_phase,?1 FROM work_attempts WHERE attempt_id=?2", params![serde_json::to_string(&attempt).unwrap(), binding.attempt_id.clone()]).unwrap();
            tx.connection().execute("INSERT INTO work_leases VALUES('report-session',?1,'active',?2,'2026-12-01T04:10:00Z')", params![i64::try_from(binding.fence).unwrap(), lease::credential_digest(&credential)]).unwrap();
            tx.connection().execute("INSERT INTO work_evidence VALUES('evidence-placement-report-attempt','report-task','report-session','{\"hostId\":\"host\"}')", []).unwrap();
            let source = SessionId::new("source-session").unwrap();
            let mut snapshot = noko_store_sqlite::session::load(tx, &source).unwrap();
            snapshot.session_id = SessionId::new(binding.session_id.clone()).unwrap();
            snapshot.root_session_id = snapshot.session_id.clone();
            snapshot.status = SessionStatus::Running;
            noko_store_sqlite::session::save(tx, &snapshot).unwrap();
            snapshot.session_id = SessionId::new("report-session").unwrap();
            snapshot.root_session_id = snapshot.session_id.clone();
            snapshot.status = SessionStatus::Running;
            noko_store_sqlite::session::save(tx, &snapshot).unwrap();
            snapshot.status = SessionStatus::Completed;
            Ok(snapshot)
        }).unwrap();
        let report_capability = host.register(report_binding).unwrap();
        report_capability
            .publish_terminal(report_snapshot.clone(), None)
            .unwrap();
        let (report_entered_tx, report_entered_rx) = mpsc::channel();
        let (report_release_tx, report_release_rx) = mpsc::channel();
        let report_provider = Arc::new(HostTaskHandoverProvider::new(
            root.clone(),
            store.clone(),
            host.clone(),
            Arc::new(ReportClock {
                entered: std::sync::Mutex::new(Some(report_entered_tx)),
                release: std::sync::Mutex::new(report_release_rx),
            }),
            NonZeroUsize::new(2).unwrap(),
        ));
        let report_schema = Schema::build(
            HandoverQuery(report_provider.clone()),
            HandoverMutation(report_provider),
            EmptySubscription,
        )
        .finish();
        let report = tokio::spawn(async move {
            report_schema.execute(Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { errors { code } } }").variables(Variables::from_json(json!({"input":{"attemptId":"report-attempt","token":URL_SAFE_NO_PAD.encode(credential),"snapshot":report_snapshot,"deliverables":[]}}))).data(fixture::actor())).await.data.into_json().unwrap()
        });
        report_entered_rx
            .recv_timeout(Duration::from_secs(10))
            .unwrap();
        let (reserved_tx, reserved_rx) = mpsc::channel();
        host.observe_next_absent_reservation("task".into(), move || reserved_tx.send(()).unwrap())
            .unwrap();
        let provider = Arc::new(HostTaskHandoverProvider::new(
            root.clone(),
            store.clone(),
            host.clone(),
            Arc::new(FakeClock::new("2026-12-01T04:00:02Z".parse().unwrap())),
            NonZeroUsize::new(2).unwrap(),
        ));
        let reconcile_binding = binding.clone();
        let reconciliation = tokio::spawn(async move {
            provider
                .reconcile_expired_owner(
                    &fixture::actor(),
                    reconcile_binding,
                    if fail { "wrong" } else { "request" }.into(),
                )
                .await
        });
        reserved_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        let (contended_tx, contended_rx) = mpsc::channel();
        host.observe_next_registration_contention("task".into(), move || {
            contended_tx.send(()).unwrap()
        })
        .unwrap();
        let (registered_tx, registered_rx) = mpsc::channel();
        let registration_host = host.clone();
        let registration_binding = binding.clone();
        let registration = std::thread::spawn(move || {
            assert!(
                registered_tx
                    .send(registration_host.register(registration_binding))
                    .is_ok()
            );
        });
        contended_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        assert!(
            registered_rx
                .recv_timeout(Duration::from_millis(100))
                .is_err()
        );
        report_release_tx.send(()).unwrap();
        let report_result = tokio::time::timeout(Duration::from_secs(10), report)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(report_result["reportAttempt"]["errors"], json!([]));
        let result = tokio::time::timeout(Duration::from_secs(10), reconciliation)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.is_err(), fail);
        let capability = registered_rx
            .recv_timeout(Duration::from_secs(10))
            .unwrap()
            .unwrap();
        registration.join().unwrap();
        host.retire(&binding).unwrap();
        drop(capability);
        drop(setup_schema);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}
