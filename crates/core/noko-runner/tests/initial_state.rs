#![cfg(unix)]

use std::{future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc};

use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{ExecutionId, SessionId, SessionSnapshot, SessionStore, StepExecution};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

struct Driver<'a>(&'a SqliteStore);
impl StepExecutionDriver for Driver<'_> {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let persisted = self.0.load(&snapshot.session_id).unwrap();
            assert_eq!(persisted.variables, json!({"answer": 42}));
            assert_eq!(persisted.metadata, json!({"owner": "principal"}));
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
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

#[tokio::test]
async fn initial_state_is_durable_before_dispatch() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let driver = Driver(&store);
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({
                "id": "demo", "nodes": [{"id": "n", "kind": "agent"}]
            }))
            .unwrap(),
        )
        .unwrap(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let id = SessionId::new("initial-state").unwrap();
    WorkflowRunner::default()
        .run_sequential_with_initial_state(
            request,
            &context,
            id.clone(),
            &runtime,
            json!({"answer": 42}),
            json!({"owner": "principal"}),
        )
        .await
        .unwrap();
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let snapshot = reopened.load(&id).unwrap();
    assert_eq!(snapshot.variables, json!({"answer": 42}));
    assert_eq!(snapshot.metadata, json!({"owner": "principal"}));
}
