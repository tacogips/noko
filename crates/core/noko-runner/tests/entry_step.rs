#![cfg(unix)]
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
    ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError,
};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    model::{StepId, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Driver(Mutex<Vec<String>>);
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.0
            .lock()
            .unwrap()
            .push(step.step.id.as_str().to_owned());
        Box::pin(async {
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
fn request(payloads: &NodePayloads) -> PreflightRequest<'_> {
    PreflightRequest { definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"s1","kind":"agent"},{"id":"s2","kind":"agent"}], "transitions":[{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2"}}]})).unwrap()).unwrap(), payloads, fresh:true, resume:false, rerun:false, max_steps:Some(2), max_loop_iterations:0, stall_recovery:None, supports_live_cross_workflow:false }
}
async fn run(
    metadata: Value,
    claimed: bool,
) -> (
    Result<SessionSnapshot, SequentialRunError>,
    Vec<String>,
    bool,
) {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let driver = Driver::default();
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
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let id = SessionId::new("entry").unwrap();
    let result = if claimed {
        let now = chrono::Utc::now();
        let initial = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("demo").unwrap(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: Some(StepId::new("s2").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata,
        };
        attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "generation")
            .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "generation").unwrap();
        WorkflowRunner::default()
            .run_sequential_claimed_fresh(
                request(&payloads),
                &validation,
                initial,
                &runtime,
                &store,
                &claim,
            )
            .await
    } else {
        WorkflowRunner::default()
            .run_sequential_with_initial_state(
                request(&payloads),
                &validation,
                id.clone(),
                &runtime,
                json!({}),
                metadata,
            )
            .await
    };
    let exists = !matches!(store.load(&id), Err(StoreError::NotFound));
    let steps = driver.0.lock().unwrap().clone();
    (result, steps, exists)
}
#[tokio::test]
async fn fresh_run_starts_at_metadata_entry_step() {
    let (r, steps, _) = run(json!({"_nokoEntryStep":"s2"}), false).await;
    r.unwrap();
    assert_eq!(steps, ["s2"]);
}
#[tokio::test]
async fn claimed_fresh_accepts_entry_step() {
    let (r, steps, _) = run(json!({"_nokoEntryStep":"s2"}), true).await;
    r.unwrap();
    assert_eq!(steps, ["s2"]);
}
#[tokio::test]
async fn unknown_entry_step_rejected_before_dispatch() {
    for value in [json!("missing"), json!(7), json!(null)] {
        let (r, steps, exists) = run(json!({"_nokoEntryStep":value}), false).await;
        assert!(matches!(r, Err(SequentialRunError::InvalidSession)));
        assert!(steps.is_empty());
        assert!(!exists);
    }
}
#[tokio::test]
async fn absent_entry_step_keeps_first_step() {
    let (r, steps, _) = run(json!({}), false).await;
    r.unwrap();
    assert_eq!(steps.first().unwrap(), "s1");
}
