use noko_adapter::workflow_plugin::composition::{OwnerMemoryStore, OwnerRoot};
use noko_adapter::workflow_plugin::{BuiltinWorkflow, memory::MemoryBuiltinWorkflow};
use noko_clock::SystemClock;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use tokio_util::sync::CancellationToken;

#[path = "builtin_memory/runner.rs"]
mod runner;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected".into())) })
    }
}
async fn run(
    bound: &MemoryBuiltinWorkflow<'_>,
    workflow: &WorkflowId,
    op: &str,
    input: Value,
) -> Result<Value, AdapterError> {
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let name = format!("noko/memory-{op}");
    bound
        .execute_for_workflow(&name, &request, PluginAuthoredContext::default(), workflow)
        .await
        .map(|result| result.output)
}
#[tokio::test]
async fn four_actions_persist_across_reopen_and_are_workflow_bound() {
    let dir = std::env::temp_dir().join(format!("noko-memory-direct-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = SystemClock;
    let workflow = WorkflowId::new("flow").unwrap();
    let other = WorkflowId::new("other").unwrap();
    let allowed = BTreeSet::from(["chat-memory".to_owned()]);
    let fallback = Fallback;
    let bound = MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                &dir,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            &clock,
        ),
        workflow_id: workflow.clone(),
        allowed_memories: allowed.clone(),
        query_limits: Default::default(),
        default_node_id: Some("node".into()),
        fallback: &fallback,
    };
    let saved = run(
        &bound,
        &workflow,
        "save",
        json!({"payload":{"text":"abc abc"},"tags":["wanted"]}),
    )
    .await
    .unwrap();
    let id = saved["record"]["recordId"].as_i64().unwrap();
    assert!(run(&bound, &other, "load", json!({})).await.is_err());
    drop(bound);
    let reopened = MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                &dir,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            &clock,
        ),
        workflow_id: workflow.clone(),
        allowed_memories: allowed,
        query_limits: Default::default(),
        default_node_id: Some("node".into()),
        fallback: &fallback,
    };
    let found = run(
        &reopened,
        &workflow,
        "search",
        json!({"matchPatterns":["missing",r"(abc) \1"],"tag":"wanted"}),
    )
    .await
    .unwrap();
    assert_eq!(found["records"].as_array().unwrap().len(), 1);
    run(
        &reopened,
        &workflow,
        "update",
        json!({"recordId":id,"payload":{"text":"changed"}}),
    )
    .await
    .unwrap();
    let loaded = run(&reopened, &workflow, "load", json!({})).await.unwrap();
    assert_eq!(loaded["records"][0]["payload"]["text"], "changed");
    let unfiltered = run(
        &reopened,
        &workflow,
        "load",
        json!({"tags":["not-present"],"relatedRecordIds":[999]}),
    )
    .await
    .unwrap();
    assert_eq!(unfiltered["records"].as_array().unwrap().len(), 1);
    let templated = run(&reopened, &workflow, "save", json!({"name":"Ada","path":"safe/p.png","payloadTemplate":{"text":"hello {{name}}"},"filePaths":["{{path}}"]})).await.unwrap();
    assert_eq!(templated["record"]["payload"]["text"], "hello Ada");
    assert_eq!(templated["record"]["nodeId"], "node");
    let loaded = run(&reopened, &workflow, "load", json!({})).await.unwrap();
    assert_eq!(loaded["filePaths"][0], "safe/p.png");
    assert!(
        loaded["recordsText"]
            .as_str()
            .unwrap()
            .contains("hello Ada")
    );
    let nested = run(
        &reopened,
        &workflow,
        "save",
        json!({"workflowInput":{"imagePaths":["safe/image.png"]},"payload":"image"}),
    )
    .await
    .unwrap();
    assert_eq!(nested["record"]["files"][0]["kind"], "image");
    assert!(
        run(
            &reopened,
            &workflow,
            "save",
            json!({"filePaths":["../escape"]})
        )
        .await
        .is_err()
    );
    assert!(
        run(
            &reopened,
            &workflow,
            "save",
            json!({"payloadTemplate":"{{missing}}"})
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(dir).unwrap();
}
