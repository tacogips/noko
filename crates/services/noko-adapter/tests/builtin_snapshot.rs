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
        Box::pin(async { Err(AdapterError("unexpected".into())) })
    }
}

#[tokio::test]
async fn expired_label_reuse_ignores_old_payload_budget_and_remains_scoped_after_reopen() {
    let dir = std::env::temp_dir().join(format!("noko-snapshot-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = FakeClock::new(SystemClock.now());
    let workflow = WorkflowId::new("flow").unwrap();
    let host = || MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                &dir,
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
    let old = call(
        &host(),
        &workflow,
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":"x".repeat(2048)}),
    )
    .await
    .unwrap();
    let old_head = old["payload"]["head"].clone();
    call(&host(), &workflow, json!({"action":"retain","storage":storage,"label":"reuse","expectedHead":old_head,"expiresInSeconds":60})).await.unwrap();
    let next = call(
        &host(),
        &workflow,
        json!({"action":"commit","storage":storage,"expectedHead":old_head,"value":"new"}),
    )
    .await
    .unwrap();
    let new_head = next["payload"]["head"].clone();
    clock.advance(std::time::Duration::from_secs(60));
    let reused = call(&host(), &workflow, json!({"action":"retain","storage":storage,"label":"reuse","expectedHead":new_head,"maxPayloadBytes":64})).await.unwrap();
    assert_eq!(reused["payload"]["value"], "new");
    let isolated = call(&host(), &workflow, json!({"action":"load-retained","storage":{"memoryId":"allowed","nodeId":"other"},"label":"reuse"})).await.unwrap();
    assert_eq!(isolated["payload"]["found"], false);
    let reopened = call(
        &host(),
        &workflow,
        json!({"action":"load-retained","storage":storage,"label":"reuse","maxPayloadBytes":64}),
    )
    .await
    .unwrap();
    assert_eq!(reopened["payload"]["head"], new_head);
    assert_eq!(reopened["payload"]["value"], "new");
    std::fs::remove_dir_all(dir).unwrap();
}
async fn call(
    host: &MemoryBuiltinWorkflow<'_>,
    workflow: &WorkflowId,
    config: Value,
) -> Result<Value, AdapterError> {
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input: json!({"v":"synthetic"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    host.execute_for_workflow(
        "noko/snapshot-store",
        &request,
        PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        },
        workflow,
    )
    .await
    .map(|o| o.output)
}
#[tokio::test]
async fn authored_snapshot_retention_reopen_and_authority() {
    let dir = std::env::temp_dir().join(format!("noko-snapshot-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = SystemClock;
    let workflow = WorkflowId::new("flow").unwrap();
    let other = WorkflowId::new("other").unwrap();
    let host = || MemoryBuiltinWorkflow {
        store: OwnerMemoryStore::new(
            &OwnerRoot::new(
                &dir,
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
    let first=call(&host(),&workflow,json!({"action":"commit","storage":storage,"expectedHead":null,"value":{"v":"{{ input.v }}"}})).await.unwrap();
    let head = first["payload"]["head"].clone();
    assert_eq!(first["payload"]["value"]["v"], "synthetic");
    assert!(
        call(
            &host(),
            &workflow,
            json!({"action":"commit","storage":storage,"expectedHead":null,"value":2})
        )
        .await
        .is_err()
    );
    call(
        &host(),
        &workflow,
        json!({"action":"retain","storage":storage,"label":"pinned","expectedHead":head}),
    )
    .await
    .unwrap();
    let second = call(
        &host(),
        &workflow,
        json!({"action":"commit","storage":storage,"expectedHead":head,"value":2}),
    )
    .await
    .unwrap();
    assert_ne!(second["payload"]["head"], head);
    let old = call(
        &host(),
        &workflow,
        json!({"action":"load-retained","storage":storage,"label":"pinned"}),
    )
    .await
    .unwrap();
    assert_eq!(old["payload"]["value"]["v"], "synthetic");
    let current = call(
        &host(),
        &workflow,
        json!({"action":"load","storage":storage}),
    )
    .await
    .unwrap();
    assert_eq!(current["payload"]["value"], 2);
    assert!(
        call(&host(), &other, json!({"action":"load","storage":storage}))
            .await
            .is_err()
    );
    assert!(
        call(
            &host(),
            &workflow,
            json!({"action":"load","storage":{"memoryId":"denied"}})
        )
        .await
        .is_err()
    );
    assert!(
        call(
            &host(),
            &workflow,
            json!({"action":"load","storage":{"memoryId":"allowed","workflowId":"other"}})
        )
        .await
        .is_err()
    );
    assert!(call(&host(),&workflow,json!({"action":"release","storage":storage,"label":"pinned","expectedHead":second["payload"]["head"]})).await.is_err());
    let released = call(
        &host(),
        &workflow,
        json!({"action":"release","storage":storage,"label":"pinned","expectedHead":head}),
    )
    .await
    .unwrap();
    assert_eq!(released["payload"]["released"], true);
    let missing = call(
        &host(),
        &workflow,
        json!({"action":"load-retained","storage":storage,"label":"pinned"}),
    )
    .await
    .unwrap();
    assert_eq!(missing["payload"]["found"], false);
    std::fs::remove_dir_all(dir).unwrap();
}
