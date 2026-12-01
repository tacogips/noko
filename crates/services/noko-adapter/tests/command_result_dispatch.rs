#![cfg(unix)]
use chrono::Utc;
use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter};
use noko_clock::SystemClock;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::MonitoredOutput,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    PluginExecutionRequest, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot,
    SessionStatus, StepExecution,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowDefinition, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc, time::Duration};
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

fn adapter(
    root: &std::path::Path,
    executable: std::path::PathBuf,
) -> Arc<WorkflowPluginAdapter<'static>> {
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(noko_adapter::command_result::CommandResultHost {
        workflow_id: WorkflowId::new("flow").unwrap(),
        executables: [executable].into(),
        working_roots: vec![root.to_owned()],
        base_directory: root.to_owned(),
        env_allowlist: Default::default(),
        allow_templated_arguments: true,
        timeout_ceiling: Duration::from_secs(5),
        runner: Arc::new(noko_procrun::SystemProcessRunner),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &root.join("admission"),
                1,
                Duration::from_secs(5),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        lifecycle: Arc::new(noko_adapter::command_result::CommandLifecycle::default()),
        fallback: Arc::new(Ports),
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
        timeout: Duration::from_secs(5),
    })
}
async fn run_authored(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    action: &str,
    input: Value,
    config: Option<Value>,
) -> Result<Value, StepFailure> {
    let id = action.to_owned();
    let mut node = json!({"id":"n", "kind":"plugin", "pluginId":id});
    if let Some(config) = config {
        node["config"] = config;
        node["version"] = json!("1");
    }
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id": workflow_id, "nodes": [node],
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
async fn authored_workflow_dispatches_host_command() {
    let root = std::env::temp_dir().join(format!("noko-command-dispatch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let executable = std::path::PathBuf::from("/bin/echo")
        .canonicalize()
        .unwrap();
    let result = run_authored(
        adapter(&root, executable.clone()),
        "flow",
        "noko/command-result",
        json!({"message":"hello"}),
        Some(json!({"executable":executable,"arguments":["{{input.message}}"]})),
    )
    .await
    .unwrap();
    assert_eq!(
        result,
        json!({"status":"completed","exit_code":0,"stdout":"hello\n","context":null})
    );
    std::fs::remove_dir_all(root).unwrap();
}
