use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::{
    model::{PluginId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unused".into()))
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        Err(AdapterError("unused".into()))
    }
}

async fn execute(
    config: Value,
    input: Value,
    version: Option<&str>,
    workflow: bool,
    cancelled: bool,
) -> Result<Value, AdapterError> {
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: "/unused".into(),
        owner_home: "/unused".into(),
        worker_executable: "/unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Ports,
        builtins: &Ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/progress-tracker").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    if cancelled {
        request.cancel.cancel();
    }
    let authored = PluginAuthoredContext {
        version,
        config: config.as_object(),
    };
    let output = if workflow {
        adapter
            .execute_for_workflow(
                &target,
                &request,
                authored,
                &WorkflowId::new("test").unwrap(),
            )
            .await?
    } else {
        adapter
            .execute_authored(&target, &request, authored)
            .await?
    };
    Ok(output.output)
}

#[tokio::test]
async fn authorized_complete_chains() {
    for workflow in [false, true] {
        let a=execute(json!({"mode":"identity-sweep","maximumTurns":2,"event":{"identity":"{{input.id}}","token":"v1","accepted":true,"advanced":true}}),json!({"id":"a"}),Some("1"),workflow,false).await.unwrap();
        let b=execute(json!({"mode":"identity-sweep","maximumTurns":2,"state":"{{input.state}}","event":{"idle":true,"accepted":true}}),json!({"state":a["payload"]["state"]}),Some("1"),workflow,false).await.unwrap();
        assert_eq!(b["payload"]["canContinue"], false);
        let c=execute(json!({"mode":"decreasing-counters","maximumTurns":2,"baseline":{"a":2},"event":{"counts":{"a":1},"accepted":true}}),json!({}),Some("1"),workflow,false).await.unwrap();
        let d=execute(json!({"mode":"decreasing-counters","maximumTurns":2,"state":"{{input.state}}","event":{"counts":{"a":0},"accepted":true}}),json!({"state":c["payload"]["state"]}),Some("1"),workflow,false).await.unwrap();
        assert_eq!(d["payload"]["canContinue"], false);
        let items = json!([{"id":"{{literal}}","eligible":true}]);
        let e = execute(
            json!({"mode":"round-robin","maximumTurns":1,"items":"{{input.items}}"}),
            json!({"items":items}),
            Some("1"),
            workflow,
            false,
        )
        .await
        .unwrap();
        assert_eq!(e["payload"]["item"], "{{literal}}");
        let f=execute(json!({"mode":"round-robin","maximumTurns":1,"items":"{{input.items}}","state":"{{input.state}}"}),json!({"items":items,"state":e["payload"]["state"]}),Some("1"),workflow,false).await.unwrap();
        assert_eq!(f["payload"]["reason"], "limit");
    }
}
#[tokio::test]
async fn proof_replay_validation_caps_and_cancellation() {
    let first=execute(json!({"mode":"identity-sweep","event":{"published":true,"accepted":true,"proofs":[{"identity":"a","token":"v1"}]}}),json!({}),Some("1"),true,false).await.unwrap();
    let second=execute(json!({"mode":"identity-sweep","state":"{{input.state}}","event":{"published":true,"accepted":true,"proofs":[{"identity":"a","token":"v1"}]}}),json!({"state":first["payload"]["state"]}),Some("1"),true,false).await.unwrap();
    assert_eq!(second["payload"]["canContinue"], false);
    for config in [
        json!({"mode":"identity-sweep","state":{"version":1}}),
        json!({"mode":"decreasing-counters","state":"{{input.state}}"}),
        json!({"mode":"identity-sweep","maximumTurns":3,"state":"{{input.state}}"}),
        json!({"mode":"identity-sweep","event":{"identity":"{{input.id}}"}}),
        json!({"mode":"round-robin","items":"prefix {{input.items}}"}),
    ] {
        assert!(
            execute(
                config,
                json!({"state":first["payload"]["state"],"id":"x".repeat(1_000_001),"items":[]}),
                Some("1"),
                true,
                false
            )
            .await
            .is_err()
        );
    }
    assert!(
        execute(
            json!({"mode":"identity-sweep"}),
            json!({}),
            Some("1"),
            true,
            true
        )
        .await
        .is_err()
    );
    assert!(
        execute(
            json!({"mode":"identity-sweep"}),
            json!({}),
            Some("2"),
            true,
            false
        )
        .await
        .is_err()
    );
}
