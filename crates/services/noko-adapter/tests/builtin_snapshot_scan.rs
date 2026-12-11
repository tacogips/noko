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
async fn scan_pages_are_bounded_sorted_scoped_and_survive_reopen() {
    let dir = std::env::temp_dir().join(format!("noko-scan-{}", uuid::Uuid::new_v4()));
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
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":{"v":1}}),
    )
    .await
    .unwrap();
    let head = &first["payload"]["head"];
    for label in ["z", "a", "m"] {
        call(
            &host(),
            &workflow,
            "noko/snapshot-store",
            json!({"action":"retain","storage":storage,"label":label,"expectedHead":head}),
        )
        .await
        .unwrap();
    }
    call(&host(), &workflow, "noko/snapshot-store", json!({"action":"retain","storage":storage,"label":"expired","expectedHead":head,"expiresInSeconds":60})).await.unwrap();
    clock.advance(std::time::Duration::from_secs(60));
    let scan = || json!({"storage":storage,"pageSize":1,"maxPages":2});
    let result = call(&host(), &workflow, "noko/snapshot-scan", scan())
        .await
        .unwrap();
    assert_eq!(result["payload"]["pages"][0][0]["label"], "a");
    assert_eq!(result["payload"]["pages"][1][0]["label"], "m");
    assert_eq!(result["payload"]["pages"][0][0]["value"], json!({"v":1}));
    assert_eq!(result["payload"]["hasMore"], true);
    assert_eq!(
        call(&host(), &workflow, "noko/snapshot-scan", scan())
            .await
            .unwrap(),
        result
    );
    let isolated = call(
        &host(),
        &workflow,
        "noko/snapshot-scan",
        json!({"storage":{"memoryId":"allowed","nodeId":"other"}}),
    )
    .await
    .unwrap();
    assert_eq!(isolated["payload"]["pages"], json!([]));
    for config in [
        json!({"storage":storage,"pageSize":0}),
        json!({"storage":storage,"maxPages":11}),
        json!({"storage":storage,"query":"SELECT * FROM records"}),
        json!({"storage":{"memoryId":"denied"}}),
        json!({"storage":{"memoryId":"allowed","workflowId":"other"}}),
    ] {
        assert!(
            call(&host(), &workflow, "noko/snapshot-scan", config)
                .await
                .is_err()
        );
    }
    std::fs::remove_dir_all(dir).unwrap();
}
