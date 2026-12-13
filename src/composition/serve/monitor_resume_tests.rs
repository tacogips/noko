//! Integration coverage for the in-process serve resume boundary.
use super::*;
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{ExecutionFactory, TrustedWorkflow},
};
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{dispatch::MonitoredOutput, execution::StagedStepOutput},
};
use noko_session::{
    Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{os::unix::fs::PermissionsExt, sync::Mutex};

// The shared fixture only needs a unique synthetic identifier in this process.
mod uuid {
    pub(super) struct Uuid;
    impl Uuid {
        pub(super) fn new_v4() -> String {
            use std::sync::atomic::{AtomicU64, Ordering};
            static NEXT: AtomicU64 = AtomicU64::new(0);
            format!("notifier-test-{}", NEXT.fetch_add(1, Ordering::Relaxed))
        }
    }
}

#[path = "../../../crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs"]
mod resume_fixture_support;

struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn admitted_system_resume_notifies_monitor_and_remote_resume_is_denied() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};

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
        clock,
        local: false,
    });
    let provider = Arc::new(resume_fixture_support::provider(
        store.clone(),
        factory.clone(),
        registry.clone(),
    ));
    let owner = ExecutionPrincipal::for_test("owner", Scope::Admin, true);
    let request = ExecuteWorkflowInput {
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
    };
    let completed = provider.execute_workflow(&owner, request).await.unwrap();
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
    store.record_serve_admission(&suspended.session_id).unwrap();
    let (events, mut notifications) = mpsc::unbounded_channel();
    let notifier = Arc::new(ResumeNotifier::new(
        provider,
        events,
        noko_redact::Redactor::new(),
    ));

    let schema = Schema::build(
        ExecutionQuery(notifier.clone()),
        ExecutionMutation(notifier.clone()),
        EmptySubscription,
    )
    .finish();
    let mutation = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId }} }}",
        suspended.session_id
    );
    let remote = ExecutionPrincipal::for_test("owner", Scope::Admin, false);
    let rejected = schema.execute(Request::new(mutation).data(remote)).await;
    assert_eq!(rejected.errors[0].message, "scope_insufficient");
    assert!(notifications.try_recv().is_err());

    let epoch = store
        .acquire_monitor(&suspended.session_id)
        .unwrap()
        .unwrap()
        .epoch;
    let args = json!({
        "session_id": suspended.session_id.as_str(),
        "epoch": epoch,
        "action": "Intervene",
    });
    let rejected =
        crate::composition::serve::tui_http::tests::manual_request(store.clone(), args.clone())
            .await;
    assert_eq!(rejected["ok"], false);
    assert!(notifications.try_recv().is_err());
    let resumed = crate::composition::serve::tui_monitor::manual_control(
        &store,
        Some(notifier.clone()),
        &args,
    );
    assert_eq!(resumed["ok"], true, "{resumed}");
    assert_eq!(
        notifications.recv().await.as_deref(),
        Some(suspended.session_id.as_str())
    );
}

#[path = "monitor_resume_target_tests.rs"]
mod target_tests;

#[tokio::test]
async fn local_serve_rerun_creates_admitted_successor() {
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
    let factory = Arc::new(resume_fixture_support::FixtureFactory {
        driver: Arc::new(resume_fixture_support::Driver {
            signal: Mutex::new(None),
            wait: false,
        }),
        clock: Arc::new(SystemClock),
        local: false,
    });
    let provider = Arc::new(resume_fixture_support::provider(
        store.clone(),
        factory,
        registry,
    ));
    let owner = ExecutionPrincipal::for_test("owner", Scope::Admin, true);
    let request = ExecuteWorkflowInput {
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
    };
    let original = provider.execute_workflow(&owner, request).await.unwrap();
    let (started, started_rx) = oneshot::channel();
    let waiting_factory = Arc::new(resume_fixture_support::FixtureFactory {
        driver: Arc::new(resume_fixture_support::Driver {
            signal: Mutex::new(Some(started)),
            wait: true,
        }),
        clock: Arc::new(SystemClock),
        local: false,
    });
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        path.join("runtime-message-log.sqlite"),
    ));
    let waiting_provider = Arc::new(resume_fixture_support::provider(
        store.clone(),
        waiting_factory,
        registry,
    ));
    let (events, _receiver) = mpsc::unbounded_channel();
    let notifier = Arc::new(ResumeNotifier::new(
        waiting_provider,
        events,
        noko_redact::Redactor::new(),
    ));
    let task_notifier = notifier.clone();
    let rerun = tokio::spawn(async move {
        task_notifier
            .rerun_session(
                &owner,
                RerunSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: original.session_id,
                    step_id: "start".into(),
                    manager_session_id: None,
                },
            )
            .await
    });
    let id = SessionId::new(
        tokio::time::timeout(std::time::Duration::from_secs(5), started_rx)
            .await
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert!(store.is_serve_admitted(&id).unwrap());
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let cancel = tokio_util::sync::CancellationToken::new();
    let redactor = noko_redact::Redactor::new();
    let mut supervisor = super::super::monitor_supervisor::MonitorSupervisor::new(
        cancel,
        clock.clone(),
        redactor.clone(),
    );
    let mut seen = std::collections::HashMap::new();
    super::super::monitor_discovery::scan(
        &store,
        &mut supervisor,
        &mut seen,
        clock.now(),
        &redactor,
        &notifier,
        (super::super::super::MonitorTimings::default(), None),
    )
    .await
    .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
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
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    supervisor.shutdown().await.unwrap();
    notifier
        .stop_as_owner(id.as_str(), "fixture", "owner")
        .await
        .unwrap();
    assert_eq!(
        rerun.await.unwrap().unwrap().status.as_deref(),
        Some("cancelled")
    );
}
