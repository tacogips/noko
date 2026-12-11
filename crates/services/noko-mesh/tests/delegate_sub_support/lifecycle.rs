use super::{Delivery, delegate_sub_support::EndpointFixture};
use noko_mesh::{
    delegate_sub::flush_sub_outbox,
    outbox::OutboxOp,
    rpc::{CancelParams, CancelResult, DelegateAck, ResultParams, WireMethod},
};
use noko_orchestrator::{
    caps::ResolvedLaunchPlan,
    ids::{AttemptId, DroneId, EscalationRequestId},
    launcher::{BoxFuture, DroneEventSink, DroneLauncher, DroneSignal, LaunchError, LaunchOutcome},
    state::{EscalationAnswer, EscalationKind},
};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[derive(Default)]
struct RetryAnswerLauncher {
    scripted: noko_orchestrator::launcher::testing::ScriptedLauncher,
    calls: AtomicUsize,
}
impl DroneLauncher for RetryAnswerLauncher {
    fn launch<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        sink: DroneEventSink,
        cancellation: CancellationToken,
    ) -> BoxFuture<'a, Result<LaunchOutcome, LaunchError>> {
        self.scripted.launch(plan, sink, cancellation)
    }
    fn answer<'a>(
        &'a self,
        drone: DroneId,
        attempt: AttemptId,
        request: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> BoxFuture<'a, Result<(), LaunchError>> {
        Box::pin(async move {
            if self.calls.fetch_add(1, Ordering::SeqCst) == 0 {
                return Err(LaunchError("transient answer failure".into()));
            }
            self.scripted.answer(drone, attempt, request, answer).await
        })
    }
}

pub(super) async fn answer_failure_retry() {
    use noko_mesh::rpc::{AnswerParams, AnswerResult};
    let launcher = Arc::new(RetryAnswerLauncher::default());
    let peer = EndpointFixture::with_launcher(Some(launcher.clone())).await;
    let task = peer.params().task_id;
    peer.store.lock().await.admit(&task, 1, 1).unwrap();
    peer.store
        .lock()
        .await
        .record_request(&task, 1, "request")
        .unwrap();
    let answer = AnswerParams {
        task_id: task,
        attempt_id: 1,
        request_id: "request".into(),
        answer: serde_json::to_value(EscalationAnswer::Text("yes".into())).unwrap(),
        epoch: peer.epoch,
    };
    let params = serde_json::to_value(answer).unwrap();
    assert!(
        peer.main
            .request(WireMethod::DroneAnswer, params.clone())
            .await
            .is_err()
    );
    let retry = peer
        .main
        .request(WireMethod::DroneAnswer, params.clone())
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_value::<AnswerResult>(retry).unwrap(),
        AnswerResult::Resolved
    );
    let duplicate = peer
        .main
        .request(WireMethod::DroneAnswer, params)
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_value::<AnswerResult>(duplicate).unwrap(),
        AnswerResult::AlreadyResolved
    );
    assert_eq!(launcher.calls.load(Ordering::SeqCst), 2);
    assert_eq!(launcher.scripted.answers.lock().unwrap().len(), 1);
}
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

fn now() -> i64 {
    i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap()
}

async fn wait_entry(peer: &EndpointFixture, op: OutboxOp) -> noko_mesh::outbox::Entry {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Some(entry) = peer
                .outbox
                .lock()
                .await
                .due("main", now() + 100_000, 20)
                .unwrap()
                .into_iter()
                .find(|e| e.key.op == op)
            {
                return entry;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

#[derive(Default)]
pub(super) struct BlockingLauncher {
    pub(super) launches: AtomicUsize,
    pub(super) started: Notify,
    pub(super) cancelled: Notify,
    pub(super) release: Notify,
}
impl DroneLauncher for BlockingLauncher {
    fn launch<'a>(
        &'a self,
        _plan: &'a ResolvedLaunchPlan,
        _sink: DroneEventSink,
        cancellation: CancellationToken,
    ) -> BoxFuture<'a, Result<LaunchOutcome, LaunchError>> {
        Box::pin(async move {
            self.launches.fetch_add(1, Ordering::SeqCst);
            self.started.notify_one();
            cancellation.cancelled().await;
            self.cancelled.notify_one();
            self.release.notified().await;
            Err(LaunchError("cancelled after teardown".into()))
        })
    }
    fn answer<'a>(
        &'a self,
        _drone: DroneId,
        _attempt: AttemptId,
        _request: EscalationRequestId,
        _answer: EscalationAnswer,
    ) -> BoxFuture<'a, Result<(), LaunchError>> {
        Box::pin(async { Ok(()) })
    }
}

pub(super) async fn cancel_running_ack_after_teardown_only() {
    let launcher = Arc::new(BlockingLauncher::default());
    let peer = EndpointFixture::with_launcher(Some(launcher.clone())).await;
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(req.clone()).await.unwrap()).unwrap(),
        DelegateAck::Accepted
    );
    tokio::time::timeout(Duration::from_secs(5), launcher.started.notified())
        .await
        .unwrap();
    let connection = peer.main.clone();
    let cancel = CancelParams {
        task_id: req.task_id,
        attempt_id: req.attempt_id,
        epoch: peer.epoch,
    };
    let task = tokio::spawn(async move {
        connection
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(cancel).unwrap(),
            )
            .await
            .unwrap()
    });
    tokio::time::timeout(Duration::from_secs(5), launcher.cancelled.notified())
        .await
        .unwrap();
    assert!(!task.is_finished());
    launcher.release.notify_one();
    let result: CancelResult = serde_json::from_value(
        tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert!(matches!(result, CancelResult::CancelAck { .. }));
    let entry = wait_entry(&peer, OutboxOp::DroneResult).await;
    let result: ResultParams = serde_json::from_str(&entry.payload_json).unwrap();
    assert_eq!(result.receipt.status, "Cancelled");
}

#[derive(Default)]
struct BlockingSecondWorkspace {
    calls: AtomicUsize,
    blocked: Notify,
    release: Notify,
}

impl noko_mesh::delegate_sub::WorkspaceImporter for BlockingSecondWorkspace {
    fn prepare<'a>(
        &'a self,
        _: &'a str,
        _: u64,
        _: &'a noko_mesh::rpc::WorkspaceSpec,
        _: &'a [noko_mesh::framing::ArtifactHeader],
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<std::path::PathBuf>> {
        Box::pin(async move {
            if self.calls.fetch_add(1, Ordering::SeqCst) == 1 {
                self.blocked.notify_one();
                self.release.notified().await;
            }
            Ok(std::path::PathBuf::new())
        })
    }

    fn result_patch<'a>(
        &'a self,
        _: &'a str,
        _: u64,
        _: &'a std::path::Path,
    ) -> noko_mesh::identity::BoxFuture<
        'a,
        std::io::Result<Option<noko_mesh::framing::ArtifactHeader>>,
    > {
        Box::pin(async { Ok(None) })
    }
}

pub(super) async fn cancel_running_while_another_workspace_prepares() {
    let launcher = Arc::new(BlockingLauncher::default());
    let workspace = Arc::new(BlockingSecondWorkspace::default());
    let peer =
        EndpointFixture::with_workspace_and_capacity(Some(launcher.clone()), workspace.clone(), 2)
            .await;
    let mut first = peer.params();
    peer.seed_staged_bundle(&mut first);
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(first.clone()).await.unwrap()).unwrap(),
        DelegateAck::Accepted
    );
    tokio::time::timeout(Duration::from_secs(5), launcher.started.notified())
        .await
        .unwrap();
    let mut second = peer.params();
    peer.seed_staged_bundle(&mut second);
    let connection = peer.main.clone();
    let preparing = tokio::spawn(async move {
        connection
            .request(
                WireMethod::DroneDelegate,
                serde_json::to_value(second).unwrap(),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(5), workspace.blocked.notified())
        .await
        .unwrap();
    let connection = peer.main.clone();
    let cancel = CancelParams {
        task_id: first.task_id,
        attempt_id: first.attempt_id,
        epoch: peer.epoch,
    };
    let cancelling = tokio::spawn(async move {
        connection
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(cancel).unwrap(),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), launcher.cancelled.notified())
        .await
        .unwrap();
    launcher.release.notify_one();
    let response = tokio::time::timeout(Duration::from_secs(2), cancelling)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(matches!(
        serde_json::from_value::<CancelResult>(response).unwrap(),
        CancelResult::CancelAck { .. }
    ));
    workspace.release.notify_one();
    assert_eq!(
        serde_json::from_value::<DelegateAck>(preparing.await.unwrap().unwrap()).unwrap(),
        DelegateAck::Accepted
    );
    launcher.release.notify_one();
}

pub(super) async fn escalation_buffered_in_outbox_while_main_offline() {
    let peer = EndpointFixture::new().await;
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    peer.launcher.scripts.lock().unwrap().push_back((
        vec![
            DroneSignal::Progress {
                seq: 1,
                step: Some("offline".into()),
                elapsed_ms: 1,
            },
            DroneSignal::Escalation {
                request_id: "request".parse().unwrap(),
                kind: EscalationKind::Question {
                    prompt: "secret-token".into(),
                    options: vec![],
                },
            },
        ],
        Err(LaunchError("finished".into())),
    ));
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(req.clone()).await.unwrap()).unwrap(),
        DelegateAck::Accepted
    );
    let entry = wait_entry(&peer, OutboxOp::DroneEscalate).await;
    assert!(!entry.payload_json.contains("secret-token"));
    assert!(entry.payload_json.contains("[REDACTED]"));
    let dbpath = peer._dirs.1.path().join("private/mesh.sqlite");
    let database = noko_mesh::db::open(&dbpath, &noko_clock::SystemClock).unwrap();
    let pending: i64 = database
        .connection()
        .query_row(
            "SELECT COUNT(*) FROM sub_requests WHERE task_id=?1 AND answer_json IS NULL",
            [&req.task_id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(pending, 1);
    let mut q = peer.outbox.lock().await;
    let time = now() + 100_000;
    assert_eq!(
        flush_sub_outbox(&mut q, &Delivery(false), "main", time, 20)
            .await
            .unwrap(),
        0
    );
    let entries = q.due("main", time + 5000, 20).unwrap();
    assert!(
        entries
            .iter()
            .any(|e| e.key.op == OutboxOp::DroneEscalate && e.attempts == 1)
    );
    assert!(
        entries
            .iter()
            .all(|e| matches!(e.key.op, OutboxOp::DroneEscalate | OutboxOp::DroneResult))
    );
    assert!(
        flush_sub_outbox(&mut q, &Delivery(true), "main", time + 5000, 20)
            .await
            .unwrap()
            >= 1
    );
    assert!(
        !q.due("main", time + 5000, 20)
            .unwrap()
            .iter()
            .any(|e| e.key.op == OutboxOp::DroneEscalate)
    );
}

struct ResultReceiver {
    artifacts: tokio::sync::mpsc::Sender<Vec<u8>>,
    calls: std::sync::atomic::AtomicUsize,
}
impl noko_mesh::transport::InboundHandler for ResultReceiver {
    fn handle(
        &self,
        mut ctx: noko_mesh::transport::InboundCtx,
    ) -> noko_mesh::identity::BoxFuture<'_, Result<serde_json::Value, noko_mesh::rpc::RpcError>>
    {
        Box::pin(async move {
            if let Some(mut stream) = ctx.artifact.take() {
                let header = serde_json::from_value(ctx.params).unwrap();
                let dir = tempfile::tempdir().unwrap();
                let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
                noko_mesh::framing::recv_artifact(
                    &mut stream,
                    &header,
                    &root,
                    "output",
                    &noko_mesh::framing::MeshLimits::default(),
                )
                .await
                .unwrap();
                self.artifacts
                    .send(std::fs::read(dir.path().join("output")).unwrap())
                    .await
                    .unwrap();
                return Ok(serde_json::Value::Null);
            }
            assert_eq!(ctx.method, WireMethod::DroneResult);
            if self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                return Ok(serde_json::json!({"Rejected":"bad digest"}));
            }
            Ok(serde_json::to_value(noko_mesh::rpc::ResultAck::Committed).unwrap())
        })
    }
}

pub(super) async fn result_retained_until_ack() {
    let peer = EndpointFixture::new().await;
    let (tx, mut rx) = tokio::sync::mpsc::channel(4);
    let receiver = Arc::new(ResultReceiver {
        artifacts: tx,
        calls: std::sync::atomic::AtomicUsize::new(0),
    });
    let main = peer.main.clone();
    let server = tokio::spawn(async move {
        let _ = main.serve_inbound(receiver).await;
    });
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    let output_path = peer._dirs.1.path().join("result.txt");
    std::fs::write(&output_path, b"delegated output").unwrap();
    peer.launcher.scripts.lock().unwrap().push_back((
        vec![],
        Ok(LaunchOutcome {
            terminal: noko_orchestrator::receipt::DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: 1,
            artifacts: vec![],
            output: noko_orchestrator::launcher::OutputPayload {
                media_type: "text/plain".into(),
                path: output_path,
            },
        }),
    ));
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(req).await.unwrap()).unwrap(),
        DelegateAck::Accepted
    );
    let entry = wait_entry(&peer, OutboxOp::DroneResult).await;
    let result: ResultParams = serde_json::from_str(&entry.payload_json).unwrap();
    assert_eq!(result.receipt.status, "Completed");
    let dbpath = peer._dirs.1.path().join("private/orchestrator.sqlite");
    let output_db = noko_orchestrator::db::open(&dbpath, &noko_clock::SystemClock).unwrap();
    let transport = noko_mesh::delegate_sub::MeshSubOutboxTransport::new(
        peer.sub.clone(),
        peer.outputs.clone(),
        output_db,
    );
    let mut q = peer.outbox.lock().await;
    let time = now() + 100_000;
    assert_eq!(
        flush_sub_outbox(&mut q, &transport, "main", time, 20)
            .await
            .unwrap(),
        0
    );
    let retained = q.due("main", time + 5000, 20).unwrap();
    assert_eq!(retained.len(), 1);
    assert_eq!(retained[0].attempts, 1);
    assert_eq!(
        flush_sub_outbox(&mut q, &transport, "main", time + 5000, 20)
            .await
            .unwrap(),
        1
    );
    assert!(q.due("main", time + 5000, 20).unwrap().is_empty());
    for _ in 0..2 {
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(5), rx.recv())
                .await
                .unwrap()
                .unwrap(),
            b"delegated output"
        );
    }
    server.abort();
}
