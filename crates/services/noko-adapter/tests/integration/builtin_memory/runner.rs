use noko_adapter::workflow_plugin::composition::{OwnerMemoryStore, OwnerRoot};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    path::Path,
    pin::Pin,
    sync::Arc,
    time::Duration,
};

use chrono::Utc;
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, memory::MemoryBuiltinWorkflow,
};
use noko_clock::SystemClock;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    PluginExecutionRequest, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot,
    SessionStatus, StepExecution, store::MemStore,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowDefinition, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected builtin".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
impl AttachmentProjector for Ports {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Ports {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}
impl StepExecutionDriver for Ports {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}

fn adapter(root: &Path, workflow: &str, _grants: &[&str]) -> Arc<WorkflowPluginAdapter<'static>> {
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                root,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            Box::leak(Box::new(SystemClock)),
        ),
        workflow_id: WorkflowId::new(workflow).unwrap(),
        allowed_memories: BTreeSet::from(["chat-memory".to_owned()]),
        query_limits: Default::default(),
        default_node_id: Some("n".into()),
        fallback: ports,
    }));
    let admission = Box::leak(Box::new(
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
    ));
    let registry = Box::leak(Box::new(PluginInvocationRegistry::new()));
    let host = Box::leak(Box::new(PluginLaunchHost {
        app_root: root.to_owned(),
        owner_home: root.to_owned(),
        worker_executable: root.join("unused"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    }));
    Arc::new(WorkflowPluginAdapter {
        stores: &[],
        admission,
        registry,
        host,
        bindings: &[],
        commands: ports,
        builtins: builtin,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(1),
    })
}

async fn run(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    action: &str,
    input: Value,
) -> Result<Value, StepFailure> {
    let id = format!("noko/memory-{action}");
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id": workflow_id, "nodes": [{"id":"n", "kind":"plugin", "pluginId":id}],
            "steps": [{"id":"step", "nodeId":"n"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog {
        allowed: [PluginId::new(&id).unwrap()].into(),
    };
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let now = Utc::now();
    let session_id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: session_id.clone(),
        root_session_id: session_id,
        parent_session_id: None,
        workflow_id: WorkflowId::new(workflow_id).unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let driver = DispatchDriver {
        workflow,
        nodes: BTreeMap::from([(
            NodeId::new("n").unwrap(),
            DispatchNode::Plugin {
                input,
                attachments: vec![],
            },
        )]),
        monitored: Arc::new(Ports),
        output: Arc::new(Ports),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: Some(adapter),
        projector: Arc::new(Ports),
        distributed: None,
    };
    driver
        .execute_and_validate(
            &driver.workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        )
        .await
        .map(|o| o.accepted_output)
}

#[tokio::test]
async fn actual_runner_reopens_all_four_memory_actions() {
    let root = std::env::temp_dir().join(format!("noko-memory-runner-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let root = root.canonicalize().unwrap();
    let first = adapter(&root, "flow", &[]);
    let saved = run(
        first,
        "flow",
        "save",
        json!({"payload":{"text":"abc abc"},"tags":["wanted"]}),
    )
    .await
    .unwrap();
    let id = saved["record"]["recordId"].as_i64().unwrap();
    let reopened = adapter(&root, "flow", &[]);
    let found = run(
        reopened.clone(),
        "flow",
        "search",
        json!({"matchPatterns":["missing",r"(abc) \1"],"tags":["wanted"]}),
    )
    .await
    .unwrap();
    assert_eq!(found["records"].as_array().unwrap().len(), 1);
    run(
        reopened.clone(),
        "flow",
        "update",
        json!({"recordId":id,"payload":{"text":"changed"}}),
    )
    .await
    .unwrap();
    let loaded = run(reopened, "flow", "load", json!({})).await.unwrap();
    assert_eq!(loaded["records"][0]["payload"]["text"], "changed");
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn linked_workflow_runs_all_actions_and_reopens_sqlite() {
    let root = std::env::temp_dir().join(format!("noko-memory-linked-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"flow", "nodes":[
                {"id":"save", "kind":"plugin", "pluginId":"noko/memory-save"},
                {"id":"search", "kind":"plugin", "pluginId":"noko/memory-search"},
                {"id":"update", "kind":"plugin", "pluginId":"noko/memory-update"},
                {"id":"load", "kind":"plugin", "pluginId":"noko/memory-load"}],
            "steps":[
                {"id":"save", "nodeId":"save", "transitions":[{"toStepId":"search"}]},
                {"id":"search", "nodeId":"search", "transitions":[{"toStepId":"update"}]},
                {"id":"update", "nodeId":"update", "transitions":[{"toStepId":"load"}]},
                {"id":"load", "nodeId":"load"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog {
        allowed: ["save", "search", "update", "load"]
            .iter()
            .map(|action| PluginId::new(format!("noko/memory-{action}")).unwrap())
            .collect(),
    };
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let payloads = NodePayloads::new();
    let validated = Arc::new(
        DefaultValidator
            .validate_with_payloads(definition.clone(), &payloads, &context)
            .unwrap(),
    );
    let nodes = [
        ("save", json!({"payload":{"text":"abc abc"}})),
        ("search", json!({"matchPatterns":[r"(abc) \1"]})),
        ("update", json!({"recordId":1,"payload":{"text":"changed"}})),
        ("load", json!({})),
    ]
    .into_iter()
    .map(|(id, input)| {
        (
            NodeId::new(id).unwrap(),
            DispatchNode::Plugin {
                input,
                attachments: vec![],
            },
        )
    })
    .collect();
    let driver = DispatchDriver {
        workflow: validated,
        nodes,
        monitored: Arc::new(Ports),
        output: Arc::new(Ports),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: Some(adapter(&root, "flow", &[])),
        projector: Arc::new(Ports),
        distributed: None,
    }
    .with_local_routes(&payloads)
    .unwrap();
    let sessions = MemStore::new();
    let runtime = SequentialRun {
        store: &sessions,
        clock: Arc::new(SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let finished = WorkflowRunner::default()
        .run_sequential(
            PreflightRequest {
                definition,
                payloads: &payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps: Some(4),
                max_loop_iterations: 0,
                stall_recovery: None,
                supports_live_cross_workflow: false,
            },
            &context,
            SessionId::new("linked").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(finished.status, SessionStatus::Completed);
    assert_eq!(finished.executions.len(), 4);
    let reopened = adapter(&root, "flow", &[]);
    let output = run(reopened, "flow", "load", json!({})).await.unwrap();
    assert_eq!(output["records"][0]["payload"]["text"], "changed");
    std::fs::remove_dir_all(root).unwrap();
}
