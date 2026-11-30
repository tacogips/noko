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
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, kv::KvBuiltinWorkflow,
};
use noko_clock::SystemClock;
use noko_memory::kvstore::KvStore;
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
    PluginExecutionRequest, PluginExecutor, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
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

fn adapter(root: &Path, workflow: &str, grants: &[&str]) -> Arc<WorkflowPluginAdapter<'static>> {
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(KvBuiltinWorkflow {
        store: KvStore::new(root, "state").unwrap(),
        workflow_id: WorkflowId::new(workflow).unwrap(),
        allowed_scopes: grants
            .iter()
            .map(|s| (*s).to_owned())
            .collect::<BTreeSet<_>>(),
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
    let id = format!("noko/kv-{action}");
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
async fn runner_dispatches_bound_kv_and_enforces_isolation() {
    let root = std::env::temp_dir().join(format!("noko-kv-dispatch-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let owner_a = root.join("a");
    let owner_b = root.join("b");
    std::fs::create_dir(&owner_a).unwrap();
    std::fs::create_dir(&owner_b).unwrap();
    let bound = adapter(&owner_a, "flow", &["shared"]);
    let other_owner = adapter(&owner_b, "flow", &[]);

    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/kv-set").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "flow".into(),
        input: json!({"key":"k","value":1}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert!(bound.execute(&target, &request).await.is_err());
    assert!(
        run(bound.clone(), "other", "set", json!({"key":"k","value":1}))
            .await
            .is_err()
    );
    assert!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"scope":"forbidden","key":"k","value":1})
        )
        .await
        .is_err()
    );
    assert!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"owner":"other","key":"k","value":1})
        )
        .await
        .is_err()
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"key":"k","value":{"n":1}})
        )
        .await
        .unwrap()["saved"],
        true
    );
    assert_eq!(
        run(bound.clone(), "flow", "get", json!({"key":"k"}))
            .await
            .unwrap()["value"],
        json!({"n":1})
    );
    assert_eq!(
        run(other_owner, "flow", "get", json!({"key":"k"}))
            .await
            .unwrap()["found"],
        false
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"scope":"shared","key":"p1","value":2})
        )
        .await
        .unwrap()["saved"],
        true
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "list",
            json!({"scope":"shared","keyPrefix":"p"})
        )
        .await
        .unwrap()["keys"],
        json!(["p1"])
    );
    assert_eq!(
        run(bound.clone(), "flow", "delete", json!({"key":"k"}))
            .await
            .unwrap()["deleted"],
        true
    );
    assert_eq!(
        run(bound, "flow", "get", json!({"key":"k"})).await.unwrap()["found"],
        false
    );
    std::fs::remove_dir_all(root).unwrap();
}
