#![cfg(unix)]
//! A projection step inside a local fanout branch records a host route, which
//! recovery must accept when it authenticates the branch history.
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        DirectDriverRegistration, ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal,
        ExecutionProvider, ExecutionRejection, ResumeSessionInput, SqliteExecutionProvider,
        TrustedWorkflow,
    },
};
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::MonitoredOutput,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

/// The agent steps; it records which of them ran.
#[derive(Default)]
struct Agent(Mutex<Vec<String>>);

impl StepExecutionDriver for Agent {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.0.lock().unwrap().push(step.step.id.to_string());
        let output = match step.step.id.as_str() {
            "split" => json!({"items": [{}, {}]}),
            other => json!({"from": other}),
        };
        Box::pin(async move {
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: json!({}),
            })
        })
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let staged = self
                .execute_and_validate(step, snapshot, execution, cancel)
                .await?;
            output.validate_in_session(step, snapshot, staged.accepted_output)
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!("the local route publisher publishes")
    }
}

struct Unused;
impl AttachmentProjector for Unused {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!("no attachments")
    }
}
impl MonitoredOutput for Unused {
    fn validate_and_stage(&self, _: &ValidatedStep, _: Value) -> Result<StagedStepOutput, String> {
        unreachable!("replaced by the local route publisher")
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!("replaced by the local route publisher")
    }
}

struct Factory(Arc<Agent>);

impl ExecutionFactory for Factory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        let definition = json!({"id":"fan-projection", "nodes":[
            {"id":"split","kind":"agent"}, {"id":"item","kind":"projection"},
            {"id":"merge","kind":"agent"}
        ], "steps":[
            {"id":"split","nodeId":"split","transitions":[{"toStepId":"item","fanout":
                {"groupId":"parts","itemsFrom":"/items","joinStepId":"merge","concurrency":1}}]},
            {"id":"item","nodeId":"item","transitions":[{"toStepId":"merge"}]},
            {"id":"merge","nodeId":"merge"}
        ]});
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(definition).unwrap(),
            )
            .unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let node = |id: &str| NodeId::new(id).unwrap();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: [
                (node("split"), DispatchNode::Monitored),
                (node("item"), DispatchNode::Projection),
                (node("merge"), DispatchNode::Monitored),
            ]
            .into(),
            monitored: self.0.clone(),
            output: Arc::new(Unused),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Unused),
            distributed: None,
        }
        .with_local_routes(payloads)
        .unwrap())
    }
}

fn sql(store: &SqliteStore, statement: &str) {
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch(statement)
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
}

fn text(store: &SqliteStore, query: &str) -> Vec<String> {
    store
        .immediate_transaction(|tx| {
            let mut statement = tx
                .connection()
                .prepare(query)
                .map_err(|error| StoreError::Backend(error.to_string()))?;
            statement
                .query_map([], |row| row.get(0))
                .and_then(Iterator::collect)
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap()
}

#[tokio::test]
async fn resume_authenticates_a_projection_step_inside_a_branch() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    for directory in [&root, &locks] {
        std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let agent = Arc::new(Agent::default());
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider =
        SqliteExecutionProvider::new(store.clone(), Arc::new(Factory(agent.clone())), clock)
            .with_execution_locks(registry)
            .with_local_routes()
            .with_direct_driver(
                DirectDriverRegistration::new("fixture-agent".into(), agent.clone()).unwrap(),
            );
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    // The first branch completes its projection; the second cannot be admitted.
    sql(
        &store,
        "CREATE TRIGGER synthetic_crash BEFORE INSERT ON workflow_attempt_proofs \
         WHEN NEW.session_id LIKE 'fanout-%' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs \
         WHERE session_id LIKE 'fanout-%') BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;",
    );
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: "trusted".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: None,
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    assert!(provider.execute_workflow(&principal, input).await.is_err());
    sql(&store, "DROP TRIGGER synthetic_crash;");
    let ids = text(
        &store,
        "SELECT session_id FROM workflow_execution_owners WHERE session_id NOT LIKE 'fanout-%'",
    );
    let id = SessionId::new(&ids[0]).unwrap();
    assert_eq!(store.load(&id).unwrap().status, SessionStatus::Running);
    assert_eq!(
        text(
            &store,
            "SELECT identity FROM workflow_execution_routes WHERE session_id LIKE 'fanout-%'"
        ),
        ["noko:projection:v1"]
    );

    let resumed = provider
        .resume_session(
            &principal,
            ResumeSessionInput {
                workflow_id: "fan-projection".into(),
                session_id: id.to_string(),
                manager_session_id: None,
            },
        )
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    assert_eq!(store.load(&id).unwrap().status, SessionStatus::Completed);
    assert_eq!(*agent.0.lock().unwrap(), ["split", "merge"]);
}
