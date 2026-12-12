//! Provider-level tests for local admission and durable claims.
use super::provider::LocalExecution;
use crate::composition::{Composition, session_store::LocalSessionStore};
use noko_graphql::execution::{
    ExecuteWorkflowInput, ExecutionFactory, ExecutionRejection, LaunchControls, TrustedWorkflow,
};
use noko_runner::{
    dispatch::{
        BackendEventReceipt, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError,
    SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

struct Output;
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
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
struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct Factory {
    definition: WorkflowDefinition,
    monitored: Arc<MonitoredDriver>,
}
impl ExecutionFactory for Factory {
    fn resolve(&self, name: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        Ok(TrustedWorkflow {
            name: name.into(),
            definition: self.definition.clone(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let nodes = workflow
            .definition
            .authored()
            .nodes
            .iter()
            .map(|node| {
                (
                    NodeId::new(node.id.as_str()).unwrap(),
                    if node.id.as_str() == "start" {
                        DispatchNode::Monitored
                    } else {
                        DispatchNode::Projection
                    },
                )
            })
            .collect();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes,
            monitored: self.monitored.clone(),
            output: Arc::new(Output),
            clock: Arc::new(noko_clock::SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
        workflow_name: "fixture".into(),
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
    }
}
fn setup(
    root: &std::path::Path,
    workflow: Value,
) -> (LocalExecution, Arc<noko_store_sqlite::SqliteStore>) {
    setup_with_delay(root, workflow, 0)
}
fn setup_with_delay(
    root: &std::path::Path,
    workflow: Value,
    delay_ms: u64,
) -> (LocalExecution, Arc<noko_store_sqlite::SqliteStore>) {
    let root = root.canonicalize().unwrap();
    let root = root.as_path();
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.into(),
        root.into(),
        root.join("app"),
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    let database = store.store.clone();
    let scenario: super::scenario::Scenario = serde_json::from_value(
        json!({"mode":"strict","nodes":{"start":[{"delayMs":delay_ms,"output":{}}]}}),
    )
    .unwrap();
    let adapter = Arc::new(
        scenario
            .into_driver(BTreeMap::from([("start".into(), "start".into())]))
            .unwrap(),
    );
    let monitored = Arc::new(MonitoredDriver {
        nodes: BTreeMap::from([(
            NodeId::new("start").unwrap(),
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter,
                    force_read_only: false,
                },
                payload: noko_session::NodePayload {
                    input: json!({}),
                    tool_policy: noko_session::ToolPolicy {
                        preset: noko_session::ToolPolicyPreset::Default,
                    },
                },
                stall: noko_workflow::model::policy::resolve_stall_recovery(None, None, None, None),
                deadline: None,
                teardown_timeout: std::time::Duration::from_secs(1),
            },
        )]),
        clock: Arc::new(noko_clock::SystemClock),
        receipt: Arc::new(Receipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Output),
    });
    let factory = Factory {
        definition: WorkflowDefinition::materialize(serde_json::from_value(workflow).unwrap())
            .unwrap(),
        monitored: monitored.clone(),
    };
    (
        LocalExecution::from_parts(
            store,
            Arc::new(factory),
            monitored,
            "local-test-driver".into(),
        )
        .unwrap(),
        database,
    )
}
fn count(store: &noko_store_sqlite::SqliteStore, table: &str) -> i64 {
    store
        .transaction(|tx| {
            tx.connection()
                .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                    row.get(0)
                })
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap()
}
#[tokio::test]
async fn local_launch_rejects_unsupported_fanout_before_session() {
    let temp = tempfile::tempdir().unwrap();
    let workflow = serde_json::from_str(include_str!(
        "../../../tests/fixtures/run/fanout_write_ownership/rejections/isolated/workflow.json"
    ))
    .unwrap();
    let (execution, store) = setup(temp.path(), workflow);
    let rejection = execution
        .launch(input(), LaunchControls::default())
        .await
        .err()
        .unwrap();
    assert_eq!(rejection.message, "Local publication is not supported");
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn local_fresh_launch_is_generation_claimed() {
    let temp = tempfile::tempdir().unwrap();
    let (execution, store) = setup(
        temp.path(),
        json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"}]}),
    );
    execution
        .launch(input(), LaunchControls::default())
        .await
        .unwrap();
    assert!(count(&store, "workflow_session_claims") > 0);
}

mod build;
mod cross_workflow;
mod git_grant;
mod linked;
mod overrides;
mod run_smoke;

mod inbound;

#[cfg(target_os = "macos")]
#[path = "tests/apple_local.rs"]
mod apple_local;

#[path = "tests/attachment.rs"]
mod attachment;
