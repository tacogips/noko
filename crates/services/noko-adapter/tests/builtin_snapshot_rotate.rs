use noko_adapter::workflow_plugin::composition::{OwnerMemoryStore, OwnerRoot};
use noko_adapter::workflow_plugin::{BuiltinWorkflow, memory::MemoryBuiltinWorkflow};
use noko_clock::{Clock, FakeClock, SystemClock};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use tokio_util::sync::CancellationToken;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}

async fn call(
    host: &MemoryBuiltinWorkflow<'_>,
    workflow: &WorkflowId,
    plugin: &str,
    config: Value,
) -> Result<Value, AdapterError> {
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    host.execute_for_workflow(
        plugin,
        &request,
        PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        },
        workflow,
    )
    .await
    .map(|outcome| outcome.output)
}

#[tokio::test]
async fn rotate_dispatch_validates_scope_and_survives_reopen() {
    let dir = std::env::temp_dir().join(format!("noko-rotate-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let root = dir.canonicalize().unwrap();
    let clock = FakeClock::new(SystemClock.now());
    let workflow = WorkflowId::new("flow").unwrap();
    let host = || MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                &root,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            &clock,
        ),
        workflow_id: workflow.clone(),
        allowed_memories: BTreeSet::from(["allowed".into()]),
        query_limits: Default::default(),
        default_node_id: Some("node".into()),
        fallback: &Fallback,
    };
    let storage = json!({"memoryId":"allowed"});
    let first = call(
        &host(),
        &workflow,
        "noko/snapshot-store",
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":1}),
    )
    .await
    .unwrap();
    for label in ["z", "a"] {
        call(&host(), &workflow, "noko/snapshot-store", json!({"action":"retain","storage":storage,"label":label,"expectedHead":first["payload"]["head"]})).await.unwrap();
    }
    let result = call(
        &host(),
        &workflow,
        "noko/snapshot-rotate",
        json!({"storage":storage,"keep":1}),
    )
    .await
    .unwrap();
    assert_eq!(
        result["payload"],
        json!({"expired":0,"removed":1,"retained":1})
    );
    let scan = call(
        &host(),
        &workflow,
        "noko/snapshot-scan",
        json!({"storage":storage}),
    )
    .await
    .unwrap();
    assert_eq!(scan["payload"]["pages"][0][0]["label"], "a");
    for config in [
        json!({"storage":storage}),
        json!({"storage":storage,"keep":257}),
        json!({"storage":{"memoryId":"denied"},"keep":0}),
        json!({"storage":{"memoryId":"allowed","workflowId":"other"},"keep":0}),
        json!({"storage":storage,"keep":0,"extra":true}),
    ] {
        assert!(
            call(&host(), &workflow, "noko/snapshot-rotate", config)
                .await
                .is_err()
        );
    }
    std::fs::remove_dir_all(dir).unwrap();
}
