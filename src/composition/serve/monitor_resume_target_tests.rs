use super::super::super::monitor_target::SessionMonitorTarget;
use super::*;
use noko_orchestrator::monitor::instance::MonitorTarget;
use noko_session::SessionStore;
use noko_sqlitex::turso::params;
use std::time::Duration;

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn target_intervenes_drains_and_links_successor() {
    exercise_target(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn target_reports_bounded_drain_timeout() {
    exercise_target(true).await;
}

async fn exercise_target(timeout: bool) {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let lock_dir = root_path.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root_path.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root_path).unwrap(),
    ));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(resume_fixture_support::FixtureFactory {
        driver: Arc::new(resume_fixture_support::Driver {
            signal: Mutex::new(None),
            wait: false,
        }),
        clock: clock.clone(),
        local: false,
    });
    let provider = Arc::new(resume_fixture_support::provider(
        store.clone(),
        factory.clone(),
        registry.clone(),
    ));
    let owner = ExecutionPrincipal::for_test("owner", Scope::Admin, true);
    let completed = provider
        .execute_workflow(
            &owner,
            ExecuteWorkflowInput {
                topic: None,
                workflow_name: "trusted".into(),
                runtime_variables: None,
                instance_identity: None,
                node_patch: None,
                max_steps: Some(3),
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            },
        )
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(
            &SessionId::new(completed.session_id).unwrap(),
            owner.id(),
        )
        .unwrap()
        .unwrap();
    let suspended = resume_fixture_support::suspend(
        &store,
        &registry,
        &factory,
        loaded.snapshot,
        &loaded.admission.unwrap(),
    )
    .await;
    let id = suspended.session_id;
    store.record_serve_admission(&id).unwrap();
    let (started, started_rx) = oneshot::channel();
    let waiting_factory = Arc::new(resume_fixture_support::FixtureFactory {
        driver: Arc::new(resume_fixture_support::Driver {
            signal: Mutex::new(Some(started)),
            wait: true,
        }),
        clock: clock.clone(),
        local: false,
    });
    let waiting_provider = Arc::new(resume_fixture_support::provider(
        store.clone(),
        waiting_factory,
        registry.clone(),
    ));
    let (events, mut notifications) = mpsc::unbounded_channel();
    let notifier = Arc::new(ResumeNotifier::new(
        waiting_provider,
        events,
        noko_redact::Redactor::new(),
    ));
    let redactor = noko_redact::Redactor::new();
    let mut supervisor = super::super::super::monitor_supervisor::MonitorSupervisor::new(
        tokio_util::sync::CancellationToken::new(),
        clock.clone(),
        redactor.clone(),
    );
    let mut seen = std::collections::HashMap::new();
    let timings = super::super::super::super::MonitorTimings::default();
    super::super::super::monitor_discovery::scan(
        &store,
        &mut supervisor,
        &mut seen,
        clock.now(),
        &redactor,
        &notifier,
        (timings, None),
    )
    .await
    .unwrap();
    let predecessor_epoch = wait_for_epoch(&store, &id, 0).await;
    let live_id = id.clone();
    let resume = {
        let notifier = notifier.clone();
        tokio::spawn(async move {
            notifier
                .resume_as_owner(live_id.as_str(), "fixture", "owner")
                .await
        })
    };
    tokio::time::timeout(Duration::from_secs(5), started_rx)
        .await
        .unwrap()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let snapshot = store.load(&id).unwrap();
            if snapshot
                .current_step_id
                .as_ref()
                .is_some_and(|step| step.as_str() == "wait")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let notified = tokio::time::timeout(Duration::from_secs(5), notifications.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(notified, id.as_str());
    let config = super::super::super::monitor_discovery::config_for(&store, &id, None)
        .unwrap()
        .unwrap();
    let replacement = Arc::new(SessionMonitorTarget::new(
        store.clone(),
        id.clone(),
        redactor,
        Some(notifier.clone()),
    ));
    supervisor
        .on_forced_resume(notified, true, replacement, config)
        .await
        .unwrap();
    let epoch = wait_for_epoch(&store, &id, predecessor_epoch).await;
    let stale = SessionMonitorTarget::new(
        store.clone(),
        id.clone(),
        noko_redact::Redactor::new(),
        Some(notifier.clone()),
    );
    assert!(
        stale
            .intervene(u64::try_from(predecessor_epoch).unwrap())
            .is_err()
    );
    assert!(store.manager_messages(&id, "owner").unwrap().is_empty());
    let target = SessionMonitorTarget::new(
        store.clone(),
        id.clone(),
        noko_redact::Redactor::new(),
        Some(notifier.clone()),
    );
    let target = if timeout {
        target.with_drain_timings(Duration::ZERO, Duration::from_millis(1))
    } else {
        target
    };
    let epoch = u64::try_from(epoch).unwrap();
    let (original_admission, restart_admission) = store.transaction(|tx| {
        let bytes: Vec<u8> = tx.connection().query_row(
            "SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1",
            params![id.as_str()], |row| row.get(0),
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        let original = bytes;
        let mut value: Value = serde_json::from_slice(&original)
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        value.as_object_mut().unwrap().remove("monitorWorkflow");
        value["monitorPolicy"] = json!({"enabled": true, "intervalSeconds": 900, "maxInstanceRestarts": 3});
        let bytes = serde_json::to_vec(&value)
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=?2 WHERE session_id=?1", params![id.as_str(), &bytes])
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok((original, bytes))
    }).unwrap();
    let restart = json!({"session_id": id.as_str(), "epoch": epoch, "action": "Restart"});
    let response = crate::composition::serve::tui_monitor::manual_control(
        &store,
        Some(notifier.clone()),
        &restart,
    );
    assert_eq!(response["ok"], false, "{response}");
    assert_eq!(response["error"], "handover requires terminal predecessor");
    assert_eq!(
        crate::composition::serve::tui_monitor::snapshot(&store).unwrap()[0]["restart_count"],
        0
    );
    store
        .transaction(|tx| {
            tx.connection().execute(
            "UPDATE workflow_execution_admissions SET admission_json=?2 WHERE session_id=?1",
            params![id.as_str(), &original_admission],
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        })
        .unwrap();
    target.intervene(epoch).unwrap();
    assert_eq!(store.manager_messages(&id, "owner").unwrap().len(), 1);
    if timeout {
        assert_eq!(
            target.cancel_and_drain(epoch).unwrap_err(),
            "session undrained: stop timed out"
        );
        let _ = resume.await.unwrap();
        supervisor.shutdown().await.unwrap();
        return;
    }
    let args = json!({"session_id": id.as_str(), "epoch": epoch, "action": "CancelAndDrain"});
    let response =
        crate::composition::serve::tui_monitor::manual_control(&store, Some(notifier), &args);
    assert_eq!(response["ok"], true, "{response}");
    let _ = resume.await.unwrap();
    assert!(store.load(&id).unwrap().status.is_terminal());
    let drain: i64 = store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT epoch FROM workflow_monitor_drains WHERE session_id=?1",
                    params![id.as_str()],
                    |row| row.get(0),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert_eq!(drain, i64::try_from(epoch).unwrap());
    store
        .transaction(|tx| {
            tx.connection().execute(
            "UPDATE workflow_execution_admissions SET admission_json=?2 WHERE session_id=?1",
            params![id.as_str(), &restart_admission],
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        })
        .unwrap();
    let (events, _notifications) = mpsc::unbounded_channel();
    let successor_notifier = Arc::new(ResumeNotifier::new(
        provider,
        events,
        noko_redact::Redactor::new(),
    ));
    let args = json!({"session_id": id.as_str(), "epoch": epoch, "action": "Restart"});
    let response = crate::composition::serve::tui_monitor::manual_control(
        &store,
        Some(successor_notifier),
        &args,
    );
    assert_eq!(response["ok"], true, "{response}");
    let successor: String = store
        .transaction(|tx| {
            tx.connection().query_row(
        "SELECT successor_id FROM workflow_monitor_restarts WHERE session_id=?1 AND epoch=?2",
        params![id.as_str(), drain], |row| row.get(0),
    ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert!(!successor.is_empty());
    let successor_id = SessionId::new(&successor).unwrap();
    assert!(store.is_serve_admitted(&successor_id).unwrap());
    let admitted = store
        .load_owned_snapshot_with_admission(&successor_id, "owner")
        .unwrap()
        .unwrap();
    assert!(admitted.admission.is_some());
    let lineage = admitted.snapshot.recovery_lineage.unwrap();
    assert_eq!(lineage.source_session_id.as_deref(), Some(id.as_str()));
    assert_eq!(lineage.parent_session_id.as_deref(), Some(id.as_str()));
    assert_eq!(lineage.root_session_id.as_deref(), Some(id.as_str()));
    supervisor.shutdown().await.unwrap();
}

async fn wait_for_epoch(store: &SqliteStore, id: &SessionId, after: i64) -> i64 {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let epoch = store.transaction(|tx| {
                tx.connection().query_row(
                    "SELECT epoch FROM workflow_monitor_authority WHERE session_id=?1 AND active=1",
                    params![id.as_str()], |row| row.get::<_, i64>(0),
                ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            });
            if let Ok(epoch) = epoch
                && epoch > after
            {
                return epoch;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

struct MutableCatalog {
    enabled: std::sync::atomic::AtomicBool,
    inner: resume_fixture_support::FixtureFactory,
}

impl ExecutionFactory for MutableCatalog {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if !self.enabled.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(ExecutionRejection {
                code: "DISABLED".into(),
                message: "disabled".into(),
            });
        }
        self.inner.resolve(name, instance)
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.inner.driver(workflow, payloads)
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn serve_launch_keeps_monitor_policy_after_catalog_disable() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let locks = path.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        path.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&path).unwrap()));
    let (started, received) = oneshot::channel();
    let factory = Arc::new(MutableCatalog {
        enabled: std::sync::atomic::AtomicBool::new(true),
        inner: resume_fixture_support::FixtureFactory {
            driver: Arc::new(resume_fixture_support::Driver {
                signal: Mutex::new(Some(started)),
                wait: true,
            }),
            clock: Arc::new(SystemClock),
            local: false,
        },
    });
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), Arc::new(SystemClock))
            .with_execution_locks(registry)
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "resume-fixture-v1".into(),
                    factory.inner.driver.clone(),
                )
                .unwrap(),
            ),
    );
    let (events, _) = mpsc::unbounded_channel();
    let notifier = Arc::new(ResumeNotifier::new(
        provider,
        events,
        noko_redact::Redactor::new(),
    ));
    let launch = {
        let notifier = notifier.clone();
        tokio::spawn(async move {
            notifier
                .execute_workflow(
                    &ExecutionPrincipal::for_test("owner", Scope::Admin, true),
                    ExecuteWorkflowInput {
                        topic: None,
                        workflow_name: "trusted".into(),
                        runtime_variables: None,
                        instance_identity: None,
                        node_patch: None,
                        max_steps: Some(3),
                        max_concurrency: None,
                        max_loop_iterations: None,
                        disable_default_loop_guard: None,
                        default_timeout_ms: None,
                        bot_id: None,
                        stall_recovery: None,
                    },
                )
                .await
        })
    };
    let id = SessionId::new(
        tokio::time::timeout(Duration::from_secs(5), received)
            .await
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert!(store.is_serve_admitted(&id).unwrap());
    factory
        .enabled
        .store(false, std::sync::atomic::Ordering::SeqCst);
    assert!(factory.resolve("trusted", None).is_err());
    let policy = super::super::super::monitor_discovery::config_for(&store, &id, None)
        .unwrap()
        .unwrap();
    assert_eq!(policy.interval, Duration::from_secs(900));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let redactor = noko_redact::Redactor::new();
    let mut supervisor = super::super::super::monitor_supervisor::MonitorSupervisor::new(
        tokio_util::sync::CancellationToken::new(),
        clock.clone(),
        redactor.clone(),
    );
    let mut seen = std::collections::HashMap::new();
    super::super::super::monitor_discovery::scan(
        &store,
        &mut supervisor,
        &mut seen,
        clock.now(),
        &redactor,
        &notifier,
        (super::super::super::super::MonitorTimings::default(), None),
    )
    .await
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let active = store
                .transaction(|tx| {
                    tx.connection()
                        .query_row(
                            "SELECT active FROM workflow_monitor_authority WHERE session_id=?1",
                            params![id.as_str()],
                            |row| row.get::<_, i64>(0),
                        )
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
                })
                .ok();
            if active == Some(1) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    supervisor.shutdown().await.unwrap();
    notifier
        .stop_as_owner(id.as_str(), "fixture", "owner")
        .await
        .unwrap();
    assert_eq!(launch.await.unwrap().unwrap().status, "cancelled");
}
