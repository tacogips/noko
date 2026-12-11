use std::{collections::BTreeMap, future::Future, path::Path, pin::Pin, sync::Arc, time::Duration};

use chrono::Utc;
use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter};
use noko_adapter::write_intent::WriteIntentBuiltinWorkflow;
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

fn adapter(root: &Path, workflow: &str) -> Arc<WorkflowPluginAdapter<'static>> {
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(WriteIntentBuiltinWorkflow {
        root: root.to_owned(),
        owner_root: noko_adapter::workflow_plugin::composition::OwnerRoot::new(
            root,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
        )
        .unwrap(),
        store_id: "state".into(),
        scope: "scope".into(),
        workflow_id: WorkflowId::new(workflow).unwrap(),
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
    config: Value,
    input: Value,
) -> Result<Value, StepFailure> {
    let id = "noko/write-intent-store".to_owned();
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id": workflow_id, "nodes": [{"id":"n", "kind":"plugin", "pluginId":id,"version":"1","config":config}],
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
async fn validated_runner_reopens_and_checks_owner_and_release() {
    let parent = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("noko-intent-runner-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&parent).unwrap();
    let root = parent.join("owner");
    let storage = json!({"rootDirectory": root, "storeId":"state", "scope":"scope"});
    let literal = r#"{"text":"{{literal}}"}"#;
    let stage = json!({"action":"stage","storage":storage,"key":"item-{{request.id}}","serializedJSON":"{{request.payload}}","selectedReference":null});
    let staged = run(
        adapter(&root, "flow"),
        "flow",
        stage,
        json!({"request":{"id":"one","payload":literal}}),
    )
    .await
    .unwrap();
    let reference = staged["reference"].clone();
    assert_eq!(reference["key"], "item-one");
    let load = json!({"action":"load","storage":storage,"reference":reference});
    let loaded = run(adapter(&root, "flow"), "flow", load.clone(), json!({}))
        .await
        .unwrap();
    assert_eq!(loaded["serializedJSON"], literal);
    let foreign = parent.join("foreign");
    let foreign_storage = json!({"rootDirectory": foreign, "storeId":"state", "scope":"scope"});
    assert!(
        run(
            adapter(&foreign, "flow"),
            "flow",
            json!({"action":"load","storage":foreign_storage,"reference":reference}),
            json!({})
        )
        .await
        .is_err()
    );
    assert!(
        run(
            adapter(&root, "flow"),
            "flow",
            json!({"action":"clear","storage":storage,"released":false}),
            json!({})
        )
        .await
        .is_err()
    );
    run(
        adapter(&root, "flow"),
        "flow",
        json!({"action":"clear","storage":storage,"released":true}),
        json!({}),
    )
    .await
    .unwrap();
    assert_eq!(
        run(adapter(&root, "flow"), "flow", load, json!({}))
            .await
            .unwrap()["found"],
        false
    );
    std::fs::remove_dir_all(parent).unwrap();
}
