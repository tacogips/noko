#![cfg(unix)]

use chrono::Utc;
use noko_clock::FakeClock;
use noko_runner::{
    attempt::TeardownResult,
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            SequentialRun, SequentialRunError, StagedStepOutput, StepExecutionDriver, StepFailure,
        },
    },
};
use noko_session::{
    ExecutionId, FailureKind, SessionId, SessionSnapshot, SessionStore, StepExecution, StoreError,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

struct OwnerStore(SqliteStore);
impl SessionStore for OwnerStore {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.reserve_attempt_proof(session, "owner", execution)
    }
    fn settle_attempt_proof(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.settle_attempt_proof(session, "owner", execution)
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.0.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        match self.0.load(&snapshot.session_id) {
            Err(StoreError::NotFound) => {
                self.0.create_owned_snapshot(snapshot, "owner", "workflow")
            }
            _ => self.0.save(snapshot),
        }
    }
}

struct Driver {
    mode: Mode,
    entered: tokio::sync::Notify,
}
#[derive(Clone, Copy)]
enum Mode {
    Complete,
    Unverified,
    Pending,
}
impl StepExecutionDriver for Driver {
    fn requires_teardown_proof(&self) -> bool {
        true
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.entered.notify_one();
            match self.mode {
                Mode::Complete => Ok(StagedStepOutput {
                    accepted_output: json!({"ok":true}),
                    pending_route_publication: json!({"next":null}),
                }),
                Mode::Unverified => Err(StepFailure {
                    kind: FailureKind::Cancelled,
                    message: "unverified cancellation".into(),
                    rerun_restart: None,
                    teardown: Some(TeardownResult::Unverified),
                }),
                Mode::Pending => std::future::pending().await,
            }
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}

fn open(root: &tempfile::TempDir) -> OwnerStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    OwnerStore(SqliteStore::from_database(
        schema::open(&root.path().canonicalize().unwrap()).unwrap(),
    ))
}
fn request(payloads: &NodePayloads) -> PreflightRequest<'_> {
    PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap(),
        payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    }
}
fn settled(store: &OwnerStore, session: &SessionId) -> bool {
    store
        .0
        .immediate_transaction(|tx| attempt_proof::require_settled(tx, session, "owner"))
        .is_ok()
}

#[tokio::test]
async fn runner_reserves_before_dispatch_and_only_settles_proven_outcomes() {
    for mode in [Mode::Complete, Mode::Unverified, Mode::Pending] {
        let root = tempfile::tempdir().unwrap();
        let store = open(&root);
        let driver = Driver {
            mode,
            entered: tokio::sync::Notify::new(),
        };
        let clock = Arc::new(FakeClock::new(Utc::now()));
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let validation = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let session = SessionId::new("session").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock,
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        {
            let run = WorkflowRunner::default();
            let operation =
                run.run_sequential(request(&payloads), &validation, session.clone(), &runtime);
            tokio::pin!(operation);
            tokio::select! {
                result = &mut operation => match mode {
                    Mode::Complete => { result.unwrap(); },
                    Mode::Unverified => assert!(matches!(result, Err(SequentialRunError::AmbiguousAttempt))),
                    Mode::Pending => panic!("pending dispatch unexpectedly returned"),
                },
                () = driver.entered.notified(), if matches!(mode, Mode::Pending) => {
                    assert!(!settled(&store, &session), "dispatch must reserve first");
                }
            }
        }
        drop(runtime);
        drop(store);
        let reopened = open(&root);
        assert_eq!(settled(&reopened, &session), matches!(mode, Mode::Complete));
        if !matches!(mode, Mode::Complete) {
            let execution = reopened.0.load(&session).unwrap().executions[0]
                .execution_id
                .clone();
            assert!(
                reopened
                    .0
                    .settle_attempt_proof(&session, "other", &execution)
                    .is_err()
            );
            assert!(
                reopened
                    .0
                    .settle_attempt_proof(&session, "owner", &ExecutionId::new("wrong").unwrap())
                    .is_err()
            );
            assert!(!settled(&reopened, &session));
        }
    }
}
