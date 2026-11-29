use noko_clock::{Clock, SystemClock};
use noko_distributed::{
    controller::FileJobController,
    dispatch::{QueuedNodeExecutor, RemoteEventSink, StopProof},
    model::{JobRequest, JobStatus, NodeRequest},
};
use noko_flock::LockRegistry;
use noko_workflow::{
    model::{NodeKind, PluginId, SleepNode},
    placement::{Placement, PlacementTarget},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Sink;
impl RemoteEventSink for Sink {
    fn emit(&self, _: &str, _: Value) {}
}
struct Proof(AtomicUsize);
impl StopProof for Proof {
    fn proves_stopped(&self) -> Pin<Box<dyn Future<Output = Result<bool, String>> + Send + '_>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(true)
        })
    }
}
fn request() -> NodeRequest {
    NodeRequest {
        execution_key: "s/e".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "work".into(),
            exports: vec![],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: Some(AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new("noko/read").unwrap(),
        }),
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports: vec![],
    }
}
#[tokio::test]
async fn validates_before_enqueue_and_preserves_preflight_on_cancellation() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(SystemClock);
    let controller = Arc::new(FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let proof = Arc::new(Proof(AtomicUsize::new(0)));
    let executor = QueuedNodeExecutor {
        controller: controller.clone(),
        clock: clock.clone(),
        events: Arc::new(Sink),
        stop_proof: proof.clone(),
    };
    assert_eq!(
        executor
            .execute(request(), Some(clock.now()), CancellationToken::new())
            .await
            .unwrap_err(),
        "remote deadline must be in the future"
    );
    let mut bad = request();
    bad.exports.push("../outside".into());
    assert!(
        executor
            .execute(bad, None, CancellationToken::new())
            .await
            .is_err()
    );
    assert!(controller.list_jobs().await.unwrap().is_empty());
    let original = request();
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert_eq!(
        executor
            .execute(original.clone(), None, cancel)
            .await
            .unwrap_err(),
        "remote execution cancelled"
    );
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(jobs[0].status, JobStatus::Cancelled);
    assert_eq!(jobs[0].request, JobRequest::Typed(Box::new(original)));
    assert_eq!(proof.0.load(Ordering::SeqCst), 1);
}

struct PendingProof(AtomicUsize);
impl StopProof for PendingProof {
    fn proves_stopped(&self) -> Pin<Box<dyn Future<Output = Result<bool, String>> + Send + '_>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            std::future::pending().await
        })
    }
}

#[tokio::test]
async fn cancellation_stop_proof_times_out_without_caller_token() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(noko_clock::FakeClock::new(chrono::Utc::now()));
    let controller = Arc::new(FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let proof = Arc::new(PendingProof(AtomicUsize::new(0)));
    let executor = QueuedNodeExecutor {
        controller: controller.clone(),
        clock: clock.clone(),
        events: Arc::new(Sink),
        stop_proof: proof.clone(),
    };
    let cancel = CancellationToken::new();
    cancel.cancel();
    let run = executor.execute(request(), None, cancel);
    tokio::pin!(run);
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            tokio::select! {
                result = &mut run => panic!("completed before timeout: {result:?}"),
                () = tokio::time::sleep(std::time::Duration::from_millis(1)) => {
                    if proof.0.load(Ordering::SeqCst) != 0 && clock.pending_waiters() != 0 { break; }
                }
            }
        }
    }).await.unwrap();
    clock.advance(std::time::Duration::from_secs(20));
    assert_eq!(
        run.await.unwrap_err(),
        "remote cancellation has no proven worker stop"
    );
    assert_eq!(
        controller.list_jobs().await.unwrap()[0].status,
        JobStatus::Cancelled
    );
}

#[derive(Default)]
struct RecordingSink(std::sync::Mutex<Vec<(String, Value)>>);
impl RemoteEventSink for RecordingSink {
    fn emit(&self, kind: &str, payload: Value) {
        self.0.lock().unwrap().push((kind.into(), payload));
    }
}

#[tokio::test]
async fn dispatcher_relays_retained_events_and_manifest_target_on_completion() {
    use noko_distributed::model::{
        JobEvent, JobOutcome, JobResult, LeaseCredentials, ReturnedArtifact,
    };
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(noko_clock::FakeClock::new(chrono::Utc::now()));
    let controller = Arc::new(FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let sink = Arc::new(RecordingSink::default());
    let executor = QueuedNodeExecutor {
        controller: controller.clone(),
        clock: clock.clone(),
        events: sink.clone(),
        stop_proof: Arc::new(Proof(AtomicUsize::new(0))),
    };
    let mut node = request();
    node.preflight_plugin_target = Some(AuthorizedPluginTarget::ManifestAction {
        package_id: "pkg".into(),
        action_name: "read".into(),
        version: "1".into(),
        integrity_digest: "sha256:abc".into(),
    });
    node.exports = vec!["out".into()];
    let expected = node.clone();
    let run =
        tokio::spawn(async move { executor.execute(node, None, CancellationToken::new()).await });
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(jobs[0].request, JobRequest::Typed(Box::new(expected)));
    let incarnation = controller.register("worker", 1).await.unwrap();
    let lease = controller
        .claim("worker", &incarnation, chrono::Duration::seconds(60))
        .await
        .unwrap()
        .unwrap()
        .lease
        .unwrap();
    let credentials = LeaseCredentials {
        worker_id: lease.worker_id,
        incarnation: lease.incarnation,
        token: lease.token,
    };
    let events: Vec<_> = (0..130)
        .map(|seq| JobEvent {
            seq,
            kind: "worker.progress".into(),
            payload: json!(seq),
            timestamp: clock.now(),
        })
        .collect();
    for batch in events.chunks(16) {
        controller
            .append_events("s/e", &credentials, batch)
            .await
            .unwrap();
    }
    let result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({"ok":true}),
        artifacts: vec![ReturnedArtifact {
            path: "out".into(),
            bytes: vec![],
            digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
        }],
        error: None,
    };
    controller
        .complete("s/e", &credentials, result.clone())
        .await
        .unwrap();
    clock.advance(std::time::Duration::from_millis(100));
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
        result
    );
    let recorded = sink.0.lock().unwrap();
    assert_eq!(
        recorded[0],
        ("remote.assignment".into(), json!({"workerId":"worker"}))
    );
    assert_eq!(
        recorded[1],
        ("remote.event_gap".into(), json!({"from":0,"to":2}))
    );
    let relayed: Vec<_> = recorded
        .iter()
        .filter(|(kind, _)| kind == "worker.progress")
        .map(|(_, payload)| payload.as_u64().unwrap())
        .collect();
    assert_eq!(relayed, (2..130).collect::<Vec<_>>());
    assert_eq!(
        recorded.last().unwrap(),
        &(
            "remote.artifact".into(),
            json!({"path":"out","digest":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"})
        )
    );
}

#[tokio::test]
async fn deadline_cancels_the_persisted_queued_job() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(noko_clock::FakeClock::new(chrono::Utc::now()));
    let controller = Arc::new(FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let executor = QueuedNodeExecutor {
        controller: controller.clone(),
        clock: clock.clone(),
        events: Arc::new(Sink),
        stop_proof: Arc::new(Proof(AtomicUsize::new(0))),
    };
    let deadline = clock.now() + chrono::Duration::seconds(1);
    let run = tokio::spawn(async move {
        executor
            .execute(request(), Some(deadline), CancellationToken::new())
            .await
    });
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while clock.pending_waiters() == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    clock.advance(std::time::Duration::from_secs(1));
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap()
            .unwrap_err(),
        "remote execution deadline exceeded"
    );
    assert_eq!(
        controller.list_jobs().await.unwrap()[0].status,
        JobStatus::Cancelled
    );
}
