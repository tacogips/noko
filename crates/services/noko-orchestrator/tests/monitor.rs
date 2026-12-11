use std::{path::PathBuf, sync::Arc, time::Duration};

use noko_orchestrator::{
    caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin, WorkspaceSnapshot,
    },
    db,
    launcher::{DroneSignal, LaunchOutcome, OutputPayload, testing::ScriptedLauncher},
    monitor::DroneSupervisor,
    output_ref::OutputStore,
    receipt::DroneTerminalStatus,
    state::{
        DroneEvent, DroneRecord, DroneState, DroneStore, EscalationAnswer, EscalationKind,
        EscalationStatus, Placement, WatchdogBudget,
    },
};
use tokio::sync::mpsc;

struct Fixture {
    _dir: tempfile::TempDir,
    supervisor: DroneSupervisor,
    launcher: Arc<ScriptedLauncher>,
    store: DroneStore,
    alerts: mpsc::Receiver<noko_orchestrator::coalesce::Alert>,
    output: PathBuf,
}
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let clock = Arc::new(noko_clock::SystemClock);
    let path = root.join("service.sqlite");
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let observer = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let launcher = Arc::new(ScriptedLauncher::default());
    let (alerts_tx, alerts) = mpsc::channel(128);
    let supervisor = DroneSupervisor::new(store, outputs, launcher.clone(), None, alerts_tx, clock);
    let output = root.join("result.txt");
    std::fs::write(&output, "output").unwrap();
    Fixture {
        _dir: dir,
        supervisor,
        launcher,
        store: observer,
        alerts,
        output,
    }
}
fn plan() -> ResolvedLaunchPlan {
    ResolvedLaunchPlan {
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        payloads: Default::default(),
        definition: serde_json::json!({}),
        definition_sha256: "0".repeat(64),
        params: serde_json::json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    }
}
fn outcome(path: PathBuf) -> LaunchOutcome {
    LaunchOutcome {
        terminal: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifacts: vec![],
        output: OutputPayload {
            media_type: "text/plain".into(),
            path,
        },
    }
}
fn script(f: &Fixture, signals: Vec<DroneSignal>) {
    f.launcher
        .scripts
        .lock()
        .unwrap()
        .push_back((signals, Ok(outcome(f.output.clone()))));
}
fn progress_event() -> DroneSignal {
    DroneSignal::Event(DroneEvent::FirstProgress)
}
fn stall_events() -> Vec<DroneSignal> {
    vec![
        progress_event(),
        DroneSignal::Event(DroneEvent::StallDetected),
        DroneSignal::Event(DroneEvent::WatchdogTick(WatchdogBudget {
            nudges_used: 1,
            max_nudges: 1,
            restarts_used: 1,
            max_restarts: 1,
        })),
    ]
}
#[tokio::test(start_paused = true)]
async fn monitor_reaches_completed_and_issues_receipt() {
    let mut f = fixture();
    let p = plan();
    script(&f, vec![progress_event()]);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Completed
    );
    let receipts = f.supervisor.take_receipts().await;
    assert_eq!(receipts.len(), 1);
    assert_eq!(receipts[0].status, DroneTerminalStatus::Completed);
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let db = db::open(&root.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    let committed: String = db
        .connection()
        .query_row(
            "SELECT ref_id FROM outputs WHERE drone = ?1 AND attempt = ?2",
            rusqlite::params![
                p.drone_id.to_string(),
                i64::try_from(u64::from(p.attempt)).unwrap()
            ],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(committed, receipts[0].output_ref.to_string());
    assert!(f.supervisor.take_receipts().await.is_empty());
}
#[tokio::test(start_paused = true)]
async fn stall_exhausted_terminates_attempt_and_escalates() {
    let mut f = fixture();
    let p = plan();
    script(&f, stall_events());
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedStalled
    );
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::StallExhausted
    );
    assert!(f.supervisor.take_receipts().await.is_empty());
}
#[tokio::test(start_paused = true)]
async fn terminal_not_restarted_without_new_attempt() {
    let mut f = fixture();
    let p = plan();
    script(&f, stall_events());
    script(&f, vec![progress_event()]);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    tokio::time::advance(Duration::from_secs(60)).await;
    assert_eq!(
        u64::from(f.store.get(p.drone_id).unwrap().unwrap().attempt),
        1
    );
    assert_eq!(f.launcher.scripts.lock().unwrap().len(), 1);
}
#[tokio::test(start_paused = true)]
async fn retry_creates_new_attempt_id() {
    let mut f = fixture();
    let p = plan();
    script(&f, stall_events());
    script(&f, vec![progress_event()]);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        u64::from(
            f.supervisor
                .retry(p.clone(), Duration::from_secs(20))
                .await
                .unwrap()
        ),
        2
    );
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Completed
    );
}
#[tokio::test(start_paused = true)]
async fn answer_resolves_once_and_forwards() {
    let mut f = fixture();
    let p = plan();
    let request: noko_orchestrator::ids::EscalationRequestId = "question-1".parse().unwrap();
    let mut signals = vec![
        progress_event(),
        DroneSignal::Escalation {
            request_id: request.clone(),
            kind: EscalationKind::Question {
                prompt: "Continue?".into(),
                options: vec!["yes".into()],
            },
        },
    ];
    signals.extend((0..5000).map(|seq| DroneSignal::Progress {
        seq,
        step: None,
        elapsed_ms: seq,
    }));
    script(&f, signals);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.alerts.recv().await.unwrap();
    let answer = EscalationAnswer::OptionId("yes".into());
    f.supervisor
        .answer(p.drone_id, request.clone(), answer.clone())
        .await
        .unwrap();
    assert!(
        f.supervisor
            .answer(p.drone_id, request.clone(), answer.clone())
            .await
            .is_err()
    );
    assert_eq!(f.launcher.answers.lock().unwrap().len(), 1);
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &request)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Answered { answer }
    );
    f.supervisor.join_next().await.unwrap().unwrap();
}

#[derive(Default)]
struct Remote;
impl noko_orchestrator::launcher::RemoteDroneExecutor for Remote {
    fn delegate<'a>(
        &'a self,
        _plan: &'a ResolvedLaunchPlan,
        _env: &'a str,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<noko_orchestrator::launcher::RemoteAck, noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(noko_orchestrator::launcher::RemoteAck { accepted: true }) })
    }
    fn cancel_remote(
        &self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(()) })
    }
    fn deliver_answer(
        &self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        _request_id: noko_orchestrator::ids::EscalationRequestId,
        _answer: EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(()) })
    }
}
#[derive(Default)]
struct DeduplicatingRemote {
    deliveries: std::sync::Mutex<
        Vec<(
            noko_orchestrator::ids::EscalationRequestId,
            EscalationAnswer,
        )>,
    >,
    applied: std::sync::Mutex<Vec<noko_orchestrator::ids::EscalationRequestId>>,
}
impl noko_orchestrator::launcher::RemoteDroneExecutor for DeduplicatingRemote {
    fn delegate<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        env: &'a str,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<noko_orchestrator::launcher::RemoteAck, noko_orchestrator::launcher::RemoteError>,
    > {
        noko_orchestrator::launcher::RemoteDroneExecutor::delegate(&Remote, plan, env)
    }
    fn cancel_remote(
        &self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(()) })
    }
    fn deliver_answer(
        &self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        request: noko_orchestrator::ids::EscalationRequestId,
        answer: EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async move {
            self.deliveries
                .lock()
                .unwrap()
                .push((request.clone(), answer));
            let mut applied = self.applied.lock().unwrap();
            if !applied.contains(&request) {
                applied.push(request);
            }
            Ok(())
        })
    }
}

#[tokio::test(start_paused = true)]
async fn answer_retry_uses_same_id_after_resolution_failure() {
    let mut f = fixture();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let remote = Arc::new(DeduplicatingRemote::default());
    let (sender, mut alerts) = mpsc::channel(8);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        f.launcher.clone(),
        Some(remote.clone()),
        sender,
        clock,
    );
    let p = plan();
    let request: noko_orchestrator::ids::EscalationRequestId = "question-retry".parse().unwrap();
    let answer = EscalationAnswer::OptionId("yes".into());
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.supervisor
        .ingest_remote_signal(p.drone_id, p.attempt, progress_event())
        .await
        .unwrap();
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Escalation {
                request_id: request.clone(),
                kind: EscalationKind::Question {
                    prompt: "Continue?".into(),
                    options: vec!["yes".into()],
                },
            },
        )
        .await
        .unwrap();
    alerts.recv().await.unwrap();
    let db = db::open(&path, &noko_clock::SystemClock).unwrap();
    db.connection().execute_batch("CREATE TRIGGER fail_answer BEFORE UPDATE ON escalations BEGIN SELECT RAISE(FAIL, 'injected failure'); END;").unwrap();
    assert!(
        f.supervisor
            .answer(p.drone_id, request.clone(), answer.clone())
            .await
            .is_err()
    );
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &request)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Pending
    );
    db.connection()
        .execute_batch("DROP TRIGGER fail_answer;")
        .unwrap();
    f.supervisor
        .answer(p.drone_id, request.clone(), answer.clone())
        .await
        .unwrap();
    assert_eq!(
        *remote.deliveries.lock().unwrap(),
        vec![
            (request.clone(), answer.clone()),
            (request.clone(), answer.clone())
        ]
    );
    assert_eq!(*remote.applied.lock().unwrap(), vec![request.clone()]);
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &request)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Answered {
            answer: answer.clone()
        }
    );
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT COUNT(*) FROM drone_events WHERE drone=?1 AND attempt=?2 AND event_json=?3",
            rusqlite::params![
                p.drone_id.to_string(),
                u64::from(p.attempt).to_string(),
                serde_json::to_string(&DroneEvent::EscalationAnswered).unwrap()
            ],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
    assert!(matches!(
        f.supervisor.answer(p.drone_id, request, answer).await,
        Err(noko_orchestrator::monitor::MonitorError::NotPending)
    ));
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Running
    );
}

fn remote_fixture() -> Fixture {
    let mut f = fixture();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, alerts) = mpsc::channel(1);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        f.launcher.clone(),
        Some(Arc::new(Remote)),
        sender,
        clock,
    );
    f.alerts = alerts;
    f
}
#[tokio::test(start_paused = true)]
async fn cancel_waits_for_teardown_confirmation() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.supervisor.cancel(p.drone_id).await.unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Cancelling
    );
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Event(DroneEvent::CancelTeardownConfirmed),
        )
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Cancelled
    );
}
#[tokio::test(start_paused = true)]
async fn hard_timeout_cancels_and_fails() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn_with_timeout(
            p.clone(),
            Executor::Remote("node".into()),
            Duration::from_secs(5),
        )
        .await
        .unwrap();
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(5)).await;
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::HardTimeout
    );
}
#[tokio::test(start_paused = true)]
async fn host_restart_marks_local_drones_failed() {
    let mut f = fixture();
    let p = plan();
    f.store
        .create(&DroneRecord {
            id: p.drone_id,
            topic: p.topic.clone(),
            attempt: p.attempt,
            state: DroneState::Running,
            placement: Placement::Local,
            origin: p.origin,
            launch_digest: p.digest.clone(),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: "now".into(),
            updated_at: "now".into(),
        })
        .unwrap();
    f.supervisor.recover_on_start().await.unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
}
#[tokio::test(start_paused = true)]
async fn monitor_count_matches_active_drones() {
    let mut f = remote_fixture();
    let a = plan();
    let b = plan();
    f.supervisor
        .spawn(a.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.supervisor
        .spawn(b.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    assert_eq!(f.supervisor.active_count().await, 2);
    f.supervisor
        .ingest_remote_signal(
            a.drone_id,
            a.attempt,
            DroneSignal::Event(DroneEvent::FailError),
        )
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(f.supervisor.active_count().await, 1);
    f.supervisor
        .ingest_remote_signal(
            b.drone_id,
            b.attempt,
            DroneSignal::Event(DroneEvent::FailError),
        )
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(f.supervisor.active_count().await, 0);
}
#[tokio::test(start_paused = true)]
async fn event_backpressure_never_drops_terminal() {
    let mut f = fixture();
    let p = plan();
    let mut signals = vec![progress_event()];
    signals.extend((0..5000).map(|seq| DroneSignal::Progress {
        seq,
        step: None,
        elapsed_ms: seq,
    }));
    script(&f, signals);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Completed
    );
    assert_eq!(f.supervisor.take_receipts().await.len(), 1);
}

#[tokio::test(start_paused = true)]
async fn local_cancel_finishes_when_launch_drains() {
    let mut f = fixture();
    let p = plan();
    script(&f, vec![]);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.cancel(p.drone_id).await.unwrap();
    let start = tokio::time::Instant::now();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(tokio::time::Instant::now(), start);
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Cancelled
    );
    assert_eq!(f.supervisor.active_count().await, 0);
}

#[tokio::test(start_paused = true)]
async fn completed_without_first_progress_is_terminal() {
    let mut f = fixture();
    let p = plan();
    script(&f, vec![]);
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    let receipts = f.supervisor.take_receipts().await;
    assert_eq!(receipts.len(), 1);
    assert_eq!(receipts[0].status, DroneTerminalStatus::FailedError);
    assert_eq!(f.supervisor.active_count().await, 0);
}

#[tokio::test(start_paused = true)]
async fn terminal_stall_answer_resolves_without_forwarding_and_requests_retry() {
    let mut f = fixture();
    let p = plan();
    script(&f, stall_events());
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    let request: noko_orchestrator::ids::EscalationRequestId = "stall-manual".parse().unwrap();
    f.store
        .create_escalation(&noko_orchestrator::state::EscalationRecord {
            drone: p.drone_id,
            attempt: p.attempt,
            request_id: request.clone(),
            kind: EscalationKind::StallExhausted,
            status: EscalationStatus::Pending,
        })
        .unwrap();
    let answer = EscalationAnswer::OptionId("retry".into());
    assert_eq!(
        f.supervisor
            .answer(p.drone_id, request.clone(), answer.clone())
            .await
            .unwrap(),
        noko_orchestrator::monitor::AnswerDisposition::RetryRequested
    );
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &request)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Answered { answer }
    );
    assert!(f.launcher.answers.lock().unwrap().is_empty());
    script(&f, vec![progress_event()]);
    assert_eq!(
        u64::from(
            f.supervisor
                .retry(p.clone(), Duration::from_secs(10))
                .await
                .unwrap()
        ),
        2
    );
    f.supervisor.join_next().await.unwrap().unwrap();
}
#[tokio::test(start_paused = true)]
async fn full_alert_channel_does_not_block_terminal_event() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    for n in 0..3 {
        let request_id = format!("request-{n}").parse().unwrap();
        f.supervisor
            .ingest_remote_signal(
                p.drone_id,
                p.attempt,
                DroneSignal::Escalation {
                    request_id,
                    kind: EscalationKind::Permission {
                        action_summary: "test".into(),
                    },
                },
            )
            .await
            .unwrap();
    }
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Event(DroneEvent::FailError),
        )
        .await
        .unwrap();
    for _ in 0..20 {
        tokio::task::yield_now().await;
    }
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert_eq!(f.supervisor.active_count().await, 0);
    for _ in 0..3 {
        f.alerts.recv().await.unwrap();
    }
    f.supervisor.join_next().await.unwrap().unwrap();
}

#[tokio::test(start_paused = true)]
async fn retry_does_not_mutate_a_terminal_but_active_attempt() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.store
        .apply_event(p.drone_id, p.attempt, &DroneEvent::FailError)
        .unwrap();
    assert!(
        f.supervisor
            .retry(p.clone(), Duration::from_secs(10))
            .await
            .is_err()
    );
    let record = f.store.get(p.drone_id).unwrap().unwrap();
    assert_eq!(record.attempt, p.attempt);
    assert_eq!(record.state, DroneState::FailedError);
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Event(DroneEvent::FailError),
        )
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
}

struct UncooperativeLauncher {
    signals: Vec<DroneSignal>,
}
impl noko_orchestrator::launcher::DroneLauncher for UncooperativeLauncher {
    fn launch<'a>(
        &'a self,
        _plan: &'a ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        _cancellation: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<LaunchOutcome, noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async move {
            for signal in &self.signals {
                sink.send(signal.clone()).await.unwrap();
            }
            std::future::pending().await
        })
    }
    fn answer<'a>(
        &'a self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        _request_id: noko_orchestrator::ids::EscalationRequestId,
        _answer: EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async { Ok(()) })
    }
}
fn uncooperative_fixture(signals: Vec<DroneSignal>) -> Fixture {
    let mut f = fixture();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, alerts) = mpsc::channel(128);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        Arc::new(UncooperativeLauncher { signals }),
        None,
        sender,
        clock,
    );
    f.alerts = alerts;
    f
}
#[tokio::test(start_paused = true)]
async fn local_hard_timeout_drops_uncooperative_launcher_after_grace() {
    let mut f = uncooperative_fixture(vec![progress_event()]);
    let p = plan();
    f.supervisor
        .spawn_with_timeout(p.clone(), Executor::Local, Duration::from_secs(10))
        .await
        .unwrap();
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(10)).await;
    tokio::task::yield_now().await;
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::HardTimeout
    );
    tokio::time::advance(Duration::from_secs(5)).await;
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
}
#[tokio::test(start_paused = true)]
async fn terminal_signal_before_deadline_does_not_raise_hard_timeout() {
    let mut f = uncooperative_fixture(stall_events());
    let p = plan();
    f.supervisor
        .spawn_with_timeout(p.clone(), Executor::Local, Duration::from_secs(2))
        .await
        .unwrap();
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedStalled
    );
    tokio::time::advance(Duration::from_secs(7)).await;
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::StallExhausted
    );
    assert!(f.alerts.try_recv().is_err());
}
#[tokio::test(start_paused = true)]
async fn pending_question_survives_store_error() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let clock = noko_clock::SystemClock;
    let db = db::open(&root.join("service.sqlite"), &clock).unwrap();
    db.connection().execute_batch("CREATE TRIGGER fail_monitor_update BEFORE UPDATE ON drones BEGIN SELECT RAISE(FAIL, 'injected'); END;").unwrap();
    let request: noko_orchestrator::ids::EscalationRequestId = "question-0".parse().unwrap();
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Escalation {
                request_id: request.clone(),
                kind: EscalationKind::Question {
                    prompt: "Continue?".into(),
                    options: vec![],
                },
            },
        )
        .await
        .unwrap();
    for _ in 0..20 {
        tokio::task::yield_now().await;
    }
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::QuestionRequested
    );
    assert!(f.supervisor.join_next().await.unwrap().is_err());
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &request)
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Pending
    );
}

#[tokio::test(start_paused = true)]
async fn remote_precommitted_escalation_reaches_supervisor() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.supervisor
        .ingest_remote_signal(p.drone_id, p.attempt, progress_event())
        .await
        .unwrap();
    let request_id: noko_orchestrator::ids::EscalationRequestId =
        "question-remote".parse().unwrap();
    let kind = EscalationKind::Question {
        prompt: "Continue?".into(),
        options: vec![],
    };
    f.store
        .create_escalation(&noko_orchestrator::state::EscalationRecord {
            drone: p.drone_id,
            attempt: p.attempt,
            request_id: request_id.clone(),
            kind: kind.clone(),
            status: EscalationStatus::Pending,
        })
        .unwrap();
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Escalation { request_id, kind },
        )
        .await
        .unwrap();
    assert_eq!(
        f.alerts.recv().await.unwrap().kind,
        noko_orchestrator::coalesce::AlertKind::QuestionRequested
    );
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::WaitingUser
    );
}

#[path = "monitor/hardening.rs"]
mod hardening;
