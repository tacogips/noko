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
        "noko/durable-queue",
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
async fn durable_fifo_retries_reopen_and_scope() {
    let dir = std::env::temp_dir().join(format!("noko-queue-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = SystemClock;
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
    let enqueue =
        |id, value| json!({"action":"enqueue","storage":storage,"requestId":id,"value":value});
    assert_eq!(
        call(&host(), &workflow, enqueue("e1", json!(1)))
            .await
            .unwrap()["payload"]["status"],
        "enqueued"
    );
    assert_eq!(
        call(&host(), &workflow, enqueue("e1", json!(1)))
            .await
            .unwrap()["payload"]["status"],
        "duplicate"
    );
    assert!(
        call(&host(), &workflow, enqueue("e1", json!(2)))
            .await
            .is_err()
    );
    call(&host(), &workflow, enqueue("e2", json!(2)))
        .await
        .unwrap();
    let consume = |id| json!({"action":"consume","storage":storage,"requestId":id});
    assert_eq!(
        call(&host(), &workflow, consume("c1")).await.unwrap()["payload"]["value"],
        1
    );
    assert_eq!(
        call(&host(), &workflow, consume("c1")).await.unwrap()["payload"]["value"],
        1
    );
    assert_eq!(
        call(&host(), &workflow, consume("c2")).await.unwrap()["payload"]["status"],
        "busy"
    );
    assert_eq!(call(&host(),&workflow,json!({"action":"consume","storage":{"memoryId":"allowed","nodeId":"other"},"requestId":"c1"})).await.unwrap()["payload"]["status"], "empty");
    let ack = json!({"action":"ack","storage":storage,"requestId":"c1"});
    assert_eq!(
        call(&host(), &workflow, ack.clone()).await.unwrap()["payload"]["status"],
        "acknowledged"
    );
    assert_eq!(
        call(&host(), &workflow, ack).await.unwrap()["payload"]["status"],
        "acknowledged"
    );
    assert_eq!(
        call(&host(), &workflow, consume("c1")).await.unwrap()["payload"]["status"],
        "acknowledged"
    );
    assert_eq!(
        call(&host(), &workflow, consume("c2")).await.unwrap()["payload"]["value"],
        2
    );
    assert!(
        call(
            &host(),
            &workflow,
            enqueue("large", json!("x".repeat(262145)))
        )
        .await
        .is_err()
    );
    assert!(
        call(
            &host(),
            &workflow,
            json!({"action":"consume","storage":{"memoryId":"unauthorized"},"requestId":"c"})
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn pending_capacity_is_bounded_and_independent_between_scopes() {
    let dir = std::env::temp_dir().join(format!("noko-queue-bound-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = SystemClock;
    let workflow = WorkflowId::new("flow").unwrap();
    let host = MemoryBuiltinWorkflow {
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
    for i in 0..256 {
        call(&host, &workflow, json!({"action":"enqueue","storage":{"memoryId":"allowed"},"requestId":format!("e{i}"),"value":i})).await.unwrap();
    }
    assert!(call(&host, &workflow, json!({"action":"enqueue","storage":{"memoryId":"allowed"},"requestId":"overflow","value":0})).await.is_err());
    assert_eq!(call(&host, &workflow, json!({"action":"enqueue","storage":{"memoryId":"allowed","tag":"other"},"requestId":"overflow","value":0})).await.unwrap()["payload"]["status"], "enqueued");
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn concurrent_claims_are_serialized_and_receipts_are_bounded() {
    use noko_memory::store::MemoryId;
    use std::sync::{Arc, Barrier};
    let dir = std::env::temp_dir().join(format!("noko-queue-race-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let clock = SystemClock;
    let store = OwnerMemoryStore::new(
        &OwnerRoot::new(
            &dir,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
        )
        .unwrap(),
        &clock,
    );
    let id = MemoryId::new("allowed").unwrap();
    store
        .durable_queue(
            &id,
            "flow",
            None,
            "queue",
            "enqueue",
            "first",
            Some(&json!("secret")),
        )
        .unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let results = std::thread::scope(|scope| {
        let handles: Vec<_> = ["c1", "c2"]
            .into_iter()
            .map(|request| {
                let barrier = barrier.clone();
                let store = &store;
                let id = &id;
                scope.spawn(move || {
                    barrier.wait();
                    store
                        .durable_queue(id, "flow", None, "queue", "consume", request, None)
                        .unwrap()
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(
        results.iter().filter(|v| v["status"] == "claimed").count(),
        1
    );
    assert_eq!(
        results
            .iter()
            .filter(|v| v["status"] == "busy" && v.get("value").is_none())
            .count(),
        1
    );
    // One claim and 1,023 acknowledged claims exhaust the lifetime receipt bound.
    let claim = if results[0]["status"] == "claimed" {
        "c1"
    } else {
        "c2"
    };
    store
        .durable_queue(&id, "flow", None, "queue", "ack", claim, None)
        .unwrap();
    for i in 1..1024 {
        let request = format!("e{i}");
        let claim = format!("claim{i}");
        store
            .durable_queue(
                &id,
                "flow",
                None,
                "queue",
                "enqueue",
                &request,
                Some(&json!(i)),
            )
            .unwrap();
        store
            .durable_queue(&id, "flow", None, "queue", "consume", &claim, None)
            .unwrap();
        store
            .durable_queue(&id, "flow", None, "queue", "ack", &claim, None)
            .unwrap();
    }
    let error = store
        .durable_queue(
            &id,
            "flow",
            None,
            "queue",
            "enqueue",
            "excess",
            Some(&json!("secret")),
        )
        .unwrap_err()
        .to_string();
    assert!(!error.contains("secret"));
    assert_eq!(
        store
            .durable_queue(&id, "flow", None, "other", "consume", "c1", None)
            .unwrap()["status"],
        "empty"
    );
    std::fs::remove_dir_all(dir).unwrap();
}
