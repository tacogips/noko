use noko_orchestrator::{
    db,
    ids::{DroneId, OutputRefId},
    launcher::{
        BoxFuture, CatalogEntry, StructuredTurn, TurnError, TurnRunner, testing::ScriptedTurnRunner,
    },
    output_ref::{DEFAULT_MAX_BYTES, OutputStore},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    router::{RouterError, RoutingQueue, build_route_input},
};
use noko_tasks::TopicId;
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::Semaphore;

fn topic() -> TopicId {
    TopicId::new("topic:general").unwrap()
}
fn input() -> Value {
    build_route_input("hello", "", &topic(), &[], &[]).unwrap()
}
fn decision() -> Value {
    json!({"kind":"Task", "archetype":null,"workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})
}

struct BlockingRunner {
    started: AtomicUsize,
    release: Semaphore,
}
impl BlockingRunner {
    fn new() -> Self {
        Self {
            started: AtomicUsize::new(0),
            release: Semaphore::new(0),
        }
    }
}
impl TurnRunner for BlockingRunner {
    fn run_structured(&self, _: StructuredTurn) -> BoxFuture<'_, Result<Value, TurnError>> {
        Box::pin(async move {
            self.started.fetch_add(1, Ordering::SeqCst);
            let permit = self.release.acquire().await.unwrap();
            permit.forget();
            Ok(decision())
        })
    }
}
async fn until_started(runner: &BlockingRunner, count: usize) {
    tokio::time::timeout(Duration::from_secs(2), async {
        while runner.started.load(Ordering::SeqCst) < count {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
}
#[test]
fn router_prompt_excludes_output_bodies() {
    let dir = tempfile::tempdir().unwrap();
    let app_root = dir.path().canonicalize().unwrap().join("private");
    let db = db::open(&app_root.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    let mut store = OutputStore::open(&app_root, db).unwrap();
    let drone = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    let receipt = DroneCompletionReceipt {
        drone_id: drone,
        topic: topic(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::now_v7()).unwrap(),
    };
    let attempt = 1_u64.try_into().unwrap();
    store
        .commit(
            drone,
            attempt,
            &topic(),
            "text/plain",
            &b"SENTINEL_DRONE_OUTPUT"[..],
            DEFAULT_MAX_BYTES,
            receipt,
        )
        .unwrap();
    let receipt = store.issue_receipt(drone, attempt).unwrap().unwrap();
    let prompt = build_route_input("hello", "", &topic(), &[receipt], &[])
        .unwrap()
        .to_string();
    assert!(!prompt.contains("SENTINEL_DRONE_OUTPUT"));
    assert!(prompt.contains(&drone.to_string()));
}
#[tokio::test]
async fn router_queue_bounded_rejects_when_full() {
    let runner = Arc::new(BlockingRunner::new());
    let queue = Arc::new(RoutingQueue::new(runner.clone(), Duration::from_secs(30)));
    let mut tasks = Vec::new();
    for _ in 0..32 {
        let q = queue.clone();
        tasks.push(tokio::spawn(async move { q.route(topic(), input()).await }));
    }
    until_started(&runner, 1).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(matches!(
        queue.route(topic(), input()).await,
        Err(RouterError::Full)
    ));
    for task in tasks {
        task.abort();
        let _ = task.await;
    }
}
#[tokio::test]
async fn router_per_topic_serialized() {
    let runner = Arc::new(BlockingRunner::new());
    let queue = Arc::new(RoutingQueue::new(runner.clone(), Duration::from_secs(3)));
    let q = queue.clone();
    let one = tokio::spawn(async move { q.route(topic(), input()).await });
    until_started(&runner, 1).await;
    let q = queue.clone();
    let two = tokio::spawn(async move { q.route(topic(), input()).await });
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(runner.started.load(Ordering::SeqCst), 1);
    runner.release.add_permits(1);
    one.await.unwrap().unwrap();
    until_started(&runner, 2).await;
    runner.release.add_permits(1);
    two.await.unwrap().unwrap();
}
#[tokio::test]
async fn router_failure_is_explicit_error() {
    let runner = Arc::new(ScriptedTurnRunner::default());
    runner
        .results
        .lock()
        .unwrap()
        .push_back(Err(TurnError("failure".into())));
    let queue = RoutingQueue::new(runner, Duration::from_secs(1));
    assert!(matches!(
        queue.route(topic(), input()).await,
        Err(RouterError::Turn(_))
    ));
}
#[tokio::test]
async fn router_timeout_enforced() {
    let queue = RoutingQueue::new(Arc::new(BlockingRunner::new()), Duration::from_millis(20));
    assert!(matches!(
        queue.route(topic(), input()).await,
        Err(RouterError::Timeout)
    ));
}

#[tokio::test]
async fn router_limits_global_concurrency_across_topics() {
    let runner = Arc::new(BlockingRunner::new());
    let queue = Arc::new(RoutingQueue::new(runner.clone(), Duration::from_secs(3)));
    let mut tasks = Vec::new();
    for name in ["topic:one", "topic:two", "topic:three"] {
        let queue = queue.clone();
        let topic = TopicId::new(name).unwrap();
        let input = build_route_input("hello", "", &topic, &[], &[]).unwrap();
        tasks.push(tokio::spawn(async move { queue.route(topic, input).await }));
    }
    until_started(&runner, 2).await;
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(runner.started.load(Ordering::SeqCst), 2);
    runner.release.add_permits(1);
    until_started(&runner, 3).await;
    runner.release.add_permits(2);
    for task in tasks {
        task.await.unwrap().unwrap();
    }
}

#[test]
fn router_input_caps_receipts_and_catalog() {
    let receipts: Vec<_> = (0..25)
        .map(|i| DroneCompletionReceipt {
            drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
            topic: topic(),
            status: DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: i,
            artifact_count: 0,
            output_ref: uuid::Uuid::now_v7().try_into().unwrap(),
        })
        .collect();
    let catalog: Vec<_> = (0..205)
        .map(|i| CatalogEntry {
            workflow_id: format!("workflow-{i}"),
            content_sha256: "unused".into(),
            tags: vec![],
            description: String::new(),
        })
        .collect();
    let input = build_route_input("hello", "", &topic(), &receipts, &catalog).unwrap();
    let selected = input["receipts"].as_array().unwrap();
    assert_eq!(selected.len(), 20);
    assert_eq!(selected[0]["d"], receipts[5].drone_id.to_string());
    assert_eq!(selected[19]["d"], receipts[24].drone_id.to_string());
    let selected = input["catalog"].as_array().unwrap();
    assert_eq!(selected.len(), 200);
    assert_eq!(selected[0]["id"], "workflow-0");
    assert_eq!(selected[199]["id"], "workflow-199");
}
