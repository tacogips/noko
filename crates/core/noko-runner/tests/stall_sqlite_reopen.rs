#![cfg(unix)]

use chrono::Utc;
use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            SequentialRun, SequentialRunError, StagedStepOutput, StepExecutionDriver, StepFailure,
        },
    },
};
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, SessionStore,
    StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};
use tempfile::TempDir;
use tokio_util::sync::CancellationToken;

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

fn request(payloads: &NodePayloads, resume: bool) -> PreflightRequest<'_> {
    PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap(),
        payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    }
}

struct Driver {
    dispatches: AtomicUsize,
    interrupt_publish: AtomicBool,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.dispatches.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({"ok":true}),
                pending_route_publication: json!({"next":null}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if self.interrupt_publish.load(Ordering::SeqCst) {
            Err("interrupted".into())
        } else {
            Ok(None)
        }
    }
}

#[tokio::test]
async fn staged_publication_replays_after_sqlite_reopen_without_redispatch() {
    let root = tempfile::tempdir().unwrap();
    let driver = Driver {
        dispatches: AtomicUsize::new(0),
        interrupt_publish: AtomicBool::new(true),
    };
    let clock = Arc::new(FakeClock::new(Utc::now()));
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let session = SessionId::new("sqlite-replay").unwrap();
    {
        let store = open(&root);
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        assert!(matches!(
            WorkflowRunner::default()
                .run_sequential(
                    request(&payloads, false),
                    &validation,
                    session.clone(),
                    &runtime
                )
                .await,
            Err(SequentialRunError::Publication(_))
        ));
        let snapshot = store.load(&session).unwrap();
        assert!(snapshot.executions[0].pending_route_publication().is_some());
        assert!(snapshot.executions[0].accepted_output.is_some());
    }
    driver.interrupt_publish.store(false, Ordering::SeqCst);
    let store = open(&root);
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let snapshot = WorkflowRunner::default()
        .run_sequential(request(&payloads, true), &validation, session, &runtime)
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(snapshot.executions.len(), 1);
    assert_eq!(snapshot.executions[0].status, ExecutionStatus::Completed);
    assert_eq!(driver.dispatches.load(Ordering::SeqCst), 1);
}
