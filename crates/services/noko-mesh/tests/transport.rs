use noko_mesh::framing::{MeshLimits, StreamClass};
use noko_mesh::transport::StreamBudget;

#[test]
fn stream_budget_restores_capacity_after_drop() {
    let limits = MeshLimits::default();
    let count = limits.max_data_streams;
    let budget = StreamBudget::new(limits);
    let mut held: Vec<_> = (0..count)
        .map(|_| budget.try_acquire(StreamClass::Artifact).unwrap())
        .collect();
    assert!(budget.try_acquire(StreamClass::Task).is_none());
    assert_eq!(budget.rejected(), 1);
    let control = budget.try_acquire(StreamClass::Control).unwrap();
    drop(held.pop());
    assert!(budget.try_acquire(StreamClass::Task).is_some());
    drop(control);
}

use noko_mesh::handshake::{HandshakeStore, NodeEpochGuard, start_node_epoch};
use noko_mesh::identity::{BoxFuture, ListenPolicy, StaticPeerResolver};
use noko_mesh::rpc::{
    ErrorCode, HelloParams, NodeRole, Response, ResponseBody, RpcError, WireMethod,
};
use noko_mesh::transport::{InboundCtx, InboundHandler, MeshConnection};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;

struct TestHandler {
    delay: Duration,
}
impl InboundHandler for TestHandler {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            tokio::time::sleep(self.delay).await;
            Ok(ctx.params)
        })
    }
}

struct Pair {
    client: MeshConnection,
    _server: MeshConnection,
    server_task: tokio::task::JoinHandle<()>,
    listener: TcpListener,
    main_store: HandshakeStore,
    sub_store: HandshakeStore,
    _dirs: (tempfile::TempDir, tempfile::TempDir),
    _guards: (NodeEpochGuard, NodeEpochGuard),
}
impl Drop for Pair {
    fn drop(&mut self) {
        self.server_task.abort();
    }
}

async fn pair(limits: MeshLimits, handler: Arc<dyn InboundHandler>) -> Pair {
    pair_with_limits(limits.clone(), limits, handler).await
}

async fn pair_with_limits(
    client_limits: MeshLimits,
    server_limits: MeshLimits,
    handler: Arc<dyn InboundHandler>,
) -> Pair {
    let a = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let b = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let ga = start_node_epoch(a.path()).unwrap();
    let gb = start_node_epoch(b.path()).unwrap();
    let main = HandshakeStore::open(a.path(), NodeRole::Main, "main").unwrap();
    let sub = HandshakeStore::open(b.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    let sub_peer = "sub-peer".parse().unwrap();
    main.enroll_peer("sub", &sub_peer, NodeRole::Sub).unwrap();
    sub.enroll_peer("main", &main_peer, NodeRole::Main).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let client_resolver = StaticPeerResolver(BTreeMap::from([(address.ip(), sub_peer)]));
    let server_resolver = StaticPeerResolver(BTreeMap::from([(address.ip(), main_peer)]));
    let (client, server) = tokio::join!(
        MeshConnection::dial(address, &client_resolver, main.clone(), client_limits),
        MeshConnection::accept(
            &listener,
            ListenPolicy::Loopback,
            &server_resolver,
            sub.clone(),
            server_limits
        )
    );
    let client = client.unwrap();
    let server = server.unwrap();
    let serving = server.clone();
    let server_task = tokio::spawn(async move {
        let _ = serving.serve_inbound(handler).await;
    });
    let hello = HelloParams {
        protocol_versions: vec![2],
        env_id: "main".into(),
        bot_id: ga.bot_id.clone(),
        epoch: ga.epoch,
        role: NodeRole::Main,
    };
    client
        .request(WireMethod::AgentHello, serde_json::to_value(hello).unwrap())
        .await
        .unwrap();
    Pair {
        client,
        _server: server,
        server_task,
        listener,
        main_store: main,
        sub_store: sub,
        _dirs: (a, b),
        _guards: (ga, gb),
    }
}

#[tokio::test]
async fn new_connection_hello_fences_old_connection() {
    let pair = pair(
        MeshLimits::default(),
        Arc::new(TestHandler {
            delay: Duration::ZERO,
        }),
    )
    .await;
    let address = pair.listener.local_addr().unwrap();
    let client_resolver = StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        "sub-peer".parse().unwrap(),
    )]));
    let server_resolver = StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        "main-peer".parse().unwrap(),
    )]));
    let (client, server) = tokio::join!(
        MeshConnection::dial(
            address,
            &client_resolver,
            pair.main_store.clone(),
            MeshLimits::default()
        ),
        MeshConnection::accept(
            &pair.listener,
            ListenPolicy::Loopback,
            &server_resolver,
            pair.sub_store.clone(),
            MeshLimits::default()
        )
    );
    let client = client.unwrap();
    let server = server.unwrap();
    let server_task = tokio::spawn(async move {
        let _ = server
            .serve_inbound(Arc::new(TestHandler {
                delay: Duration::ZERO,
            }))
            .await;
    });
    assert!(
        pair.client
            .request(
                WireMethod::AgentHeartbeat,
                json!({"epoch": pair._guards.0.epoch}),
            )
            .await
            .is_ok()
    );
    let epoch = pair._guards.0.epoch + 1;
    let hello = HelloParams {
        protocol_versions: vec![2],
        env_id: "main".into(),
        bot_id: "new-bot".into(),
        epoch,
        role: NodeRole::Main,
    };
    client
        .request(WireMethod::AgentHello, serde_json::to_value(hello).unwrap())
        .await
        .unwrap();
    let mut old_stream = pair.client.open_stream(StreamClass::Control).await.unwrap();
    let request = json!({"jsonrpc": "2.0", "id": 42, "method": "agent/heartbeat", "params": {"epoch": pair._guards.0.epoch}});
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    noko_mesh::framing::write_frame(
        &mut old_stream,
        &serde_json::to_vec(&request).unwrap(),
        deadline,
    )
    .await
    .unwrap();
    let frame = noko_mesh::framing::read_frame(&mut old_stream, &MeshLimits::default(), deadline)
        .await
        .unwrap();
    let response: Response = serde_json::from_slice(&frame).unwrap();
    assert_eq!(response.id, 42);
    match response.body {
        ResponseBody::Error { error } => assert_eq!(error.code, ErrorCode::StaleEpoch.as_i64()),
        other => panic!("expected StaleEpoch response, got {other:?}"),
    }
    assert!(
        client
            .request(WireMethod::AgentHeartbeat, json!({"epoch": epoch}))
            .await
            .is_ok()
    );
    server_task.abort();
}

#[tokio::test]
async fn request_deadline_enforced() {
    let limits = MeshLimits {
        handler_timeout: Duration::from_millis(100),
        ..MeshLimits::default()
    };
    let pair = pair(
        limits,
        Arc::new(TestHandler {
            delay: Duration::from_secs(1),
        }),
    )
    .await;
    let started = tokio::time::Instant::now();
    assert!(
        pair.client
            .request(WireMethod::AgentHeartbeat, json!({"epoch": 1}))
            .await
            .is_err()
    );
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[tokio::test]
async fn oversized_frame_closes_stream_not_connection() {
    let limits = MeshLimits {
        max_frame_bytes: 256,
        ..MeshLimits::default()
    };
    let pair = pair(
        limits,
        Arc::new(TestHandler {
            delay: Duration::ZERO,
        }),
    )
    .await;
    assert!(
        pair.client
            .request(
                WireMethod::AgentHeartbeat,
                json!({"epoch": 1, "padding": "x".repeat(1024)})
            )
            .await
            .is_err()
    );
    let reply = pair
        .client
        .request(WireMethod::AgentHeartbeat, json!({"epoch": 1}))
        .await
        .unwrap();
    assert_eq!(reply, json!({"epoch": 1}));
}

fn artifact_header(bytes: &[u8]) -> noko_mesh::framing::ArtifactHeader {
    use std::fmt::Write;
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut sha256 = String::new();
    for byte in digest.as_ref() {
        write!(&mut sha256, "{byte:02x}").unwrap();
    }
    noko_mesh::framing::ArtifactHeader {
        purpose: noko_mesh::framing::ArtifactPurpose::Workspace,
        task_id: "task".into(),
        attempt_id: 1,
        sha256,
        byte_len: bytes.len() as u64,
        media_type: "application/octet-stream".into(),
    }
}

#[tokio::test]
async fn tampered_artifact_does_not_modify_sink() {
    let header = artifact_header(b"original bytes");
    let mut source = &b"tampered bytes"[..];
    let dir = tempfile::tempdir().unwrap();
    let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
    std::fs::write(dir.path().join("artifact"), b"existing").unwrap();
    let error = noko_mesh::framing::recv_artifact(
        &mut source,
        &header,
        &root,
        "artifact",
        &MeshLimits::default(),
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
    assert_eq!(
        std::fs::read(dir.path().join("artifact")).unwrap(),
        b"existing"
    );
}

struct ArtifactReceiver(tokio::sync::mpsc::Sender<Vec<u8>>);
impl InboundHandler for ArtifactReceiver {
    fn handle(&self, mut ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            let header: noko_mesh::framing::ArtifactHeader =
                serde_json::from_value(ctx.params).unwrap();
            let dir = tempfile::tempdir().unwrap();
            let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
            noko_mesh::framing::recv_artifact(
                ctx.artifact.as_mut().unwrap(),
                &header,
                &root,
                "artifact",
                &MeshLimits::default(),
            )
            .await
            .unwrap();
            self.0
                .send(std::fs::read(dir.path().join("artifact")).unwrap())
                .await
                .unwrap();
            Ok(Value::Null)
        })
    }
}

struct TamperedArtifactReceiver(tokio::sync::mpsc::Sender<(std::io::ErrorKind, Vec<u8>)>);
impl InboundHandler for TamperedArtifactReceiver {
    fn handle(&self, mut ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            let header = serde_json::from_value(ctx.params).unwrap();
            let dir = tempfile::tempdir().unwrap();
            let root = noko_fsafe::Root::open(dir.path(), false, None).unwrap();
            std::fs::write(dir.path().join("artifact"), b"existing").unwrap();
            let error = noko_mesh::framing::recv_artifact(
                ctx.artifact.as_mut().unwrap(),
                &header,
                &root,
                "artifact",
                &MeshLimits::default(),
            )
            .await
            .unwrap_err();
            self.0
                .send((
                    error.kind(),
                    std::fs::read(dir.path().join("artifact")).unwrap(),
                ))
                .await
                .unwrap();
            Ok(Value::Null)
        })
    }
}

#[tokio::test]
async fn tampered_artifact_over_mesh_is_not_published() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let pair = pair(
        MeshLimits::default(),
        Arc::new(TamperedArtifactReceiver(tx)),
    )
    .await;
    let header = artifact_header(b"original bytes");
    let mut stream = pair
        .client
        .open_stream(StreamClass::Artifact)
        .await
        .unwrap();
    noko_mesh::framing::write_artifact_header(
        &mut stream,
        &header,
        tokio::time::Instant::now() + Duration::from_secs(2),
    )
    .await
    .unwrap();
    stream.write_all(b"tampered bytes").await.unwrap();
    stream.shutdown().await.unwrap();
    let (kind, contents) = tokio::time::timeout(Duration::from_secs(2), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(kind, std::io::ErrorKind::InvalidData);
    assert_eq!(contents, b"existing");
}

#[tokio::test]
async fn artifact_roundtrip_verified() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let pair = pair(MeshLimits::default(), Arc::new(ArtifactReceiver(tx))).await;
    let data = b"artifact bytes with integrity checking";
    let mut writer = pair
        .client
        .open_artifact(&artifact_header(data))
        .await
        .unwrap();
    writer.write_all(data).await.unwrap();
    writer.finish().await.unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .unwrap()
            .unwrap(),
        data
    );
}

#[tokio::test]
async fn artifact_finish_rejects_invalid_digests_before_opening_stream() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let pair = pair(MeshLimits::default(), Arc::new(ArtifactReceiver(tx))).await;
    let data = b"abc";
    let valid = artifact_header(data);
    let mut malformed = valid.clone();
    malformed.sha256.pop();
    assert!(
        matches!(pair.client.open_artifact(&malformed).await, Err(e) if e.kind() == std::io::ErrorKind::InvalidData)
    );
    let mut mismatch = valid.clone();
    mismatch.sha256 = "0".repeat(64);
    let mut writer = pair.client.open_artifact(&mismatch).await.unwrap();
    writer.write_all(data).await.unwrap();
    assert_eq!(
        writer.finish().await.unwrap_err().kind(),
        std::io::ErrorKind::InvalidData
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(250), rx.recv())
            .await
            .is_err()
    );
    let mut uppercase = valid;
    uppercase.sha256.make_ascii_uppercase();
    let mut writer = pair.client.open_artifact(&uppercase).await.unwrap();
    writer.write_all(data).await.unwrap();
    writer.finish().await.unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .unwrap()
            .unwrap(),
        data
    );
    assert_eq!(pair._server.rejected_streams(), 0);
}

#[tokio::test]
async fn artifact_purpose_obeys_same_role_policy_as_rpc() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let pair = pair(MeshLimits::default(), Arc::new(ArtifactReceiver(tx))).await;
    assert!(
        pair.client
            .request(
                WireMethod::DroneResult,
                json!({"epoch": pair._guards.0.epoch})
            )
            .await
            .is_err()
    );
    let bytes = b"forbidden output";
    let mut header = artifact_header(bytes);
    header.purpose = noko_mesh::framing::ArtifactPurpose::Output;
    if let Ok(mut writer) = pair.client.open_artifact(&header).await {
        let _ = writer.write_all(bytes).await;
        let _ = writer.finish().await;
    }
    assert!(
        tokio::time::timeout(Duration::from_millis(250), rx.recv())
            .await
            .is_err()
    );
}

struct SlowArtifactHandler(tokio::sync::mpsc::Sender<()>);
impl InboundHandler for SlowArtifactHandler {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            if ctx.artifact.is_some() {
                self.0.send(()).await.unwrap();
                std::future::pending::<()>().await;
            }
            Ok(ctx.params)
        })
    }
}

#[tokio::test]
async fn control_not_starved_by_saturated_artifact() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(16);
    let pair = pair(MeshLimits::default(), Arc::new(SlowArtifactHandler(tx))).await;
    let data = vec![0u8; 4 * 1024 * 1024];
    let header = artifact_header(&data);
    let mut writers = Vec::new();
    for _ in 0..16 {
        let mut writer = pair
            .client
            .open_stream(StreamClass::Artifact)
            .await
            .unwrap();
        noko_mesh::framing::write_artifact_header(
            &mut writer,
            &header,
            tokio::time::Instant::now() + Duration::from_secs(2),
        )
        .await
        .unwrap();
        let bytes = data.clone();
        writers.push(tokio::spawn(async move {
            let _ = writer.write_all(&bytes).await;
        }));
    }
    for _ in 0..16 {
        tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
    }
    let result = tokio::time::timeout(
        Duration::from_secs(1),
        pair.client
            .request(WireMethod::AgentHeartbeat, json!({"epoch": 1})),
    )
    .await;
    for writer in writers {
        writer.abort();
    }
    assert!(result.unwrap().is_ok());
}

struct BudgetHandler {
    entered: tokio::sync::mpsc::Sender<()>,
    release: tokio::sync::Semaphore,
}
impl InboundHandler for BudgetHandler {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            self.entered.send(()).await.unwrap();
            self.release.acquire().await.unwrap().forget();
            Ok(ctx.params)
        })
    }
}

#[tokio::test]
async fn excess_streams_reset_and_budget_restored() {
    let (entered, mut observed) = tokio::sync::mpsc::channel(2);
    let handler = Arc::new(BudgetHandler {
        entered,
        release: tokio::sync::Semaphore::new(0),
    });
    let limits = MeshLimits {
        max_data_streams: 1,
        handler_timeout: Duration::from_secs(3),
        ..MeshLimits::default()
    };
    let pair = pair(limits, handler.clone()).await;
    let client = pair.client.clone();
    let first = tokio::spawn(async move {
        client
            .request(WireMethod::WorkflowBundlePush, json!({"epoch": 1}))
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), observed.recv())
        .await
        .unwrap()
        .unwrap();
    let excess = tokio::time::timeout(
        Duration::from_secs(2),
        pair.client
            .request(WireMethod::WorkflowBundlePush, json!({"epoch": 1})),
    )
    .await
    .unwrap();
    assert!(excess.is_err());
    assert_eq!(pair._server.rejected_streams(), 1);
    handler.release.add_permits(1);
    first.await.unwrap().unwrap();
    let client = pair.client.clone();
    let third = tokio::spawn(async move {
        client
            .request(WireMethod::WorkflowBundlePush, json!({"epoch": 1}))
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), observed.recv())
        .await
        .unwrap()
        .unwrap();
    handler.release.add_permits(1);
    third.await.unwrap().unwrap();
}

async fn heartbeat_response(pair: &Pair) -> Response {
    let mut stream = pair.client.open_stream(StreamClass::Control).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let request = json!({"jsonrpc":"2.0", "id":41, "method":"agent/heartbeat", "params":{"epoch":pair._guards.0.epoch}});
    noko_mesh::framing::write_frame(
        &mut stream,
        &serde_json::to_vec(&request).unwrap(),
        deadline,
    )
    .await
    .unwrap();
    let frame = noko_mesh::framing::read_frame(&mut stream, &MeshLimits::default(), deadline)
        .await
        .unwrap();
    serde_json::from_slice(&frame).unwrap()
}

#[tokio::test]
async fn request_handler_timeout_returns_internal_error() {
    let pair = pair(
        MeshLimits {
            handler_timeout: Duration::from_millis(100),
            ..MeshLimits::default()
        },
        Arc::new(TestHandler {
            delay: Duration::from_secs(1),
        }),
    )
    .await;
    match heartbeat_response(&pair).await.body {
        ResponseBody::Error { error } => assert_eq!(error.code, ErrorCode::InternalError.as_i64()),
        other => panic!("expected internal error, got {other:?}"),
    }
}

#[tokio::test]
async fn request_store_failure_returns_internal_error() {
    let pair = pair(
        MeshLimits::default(),
        Arc::new(TestHandler {
            delay: Duration::ZERO,
        }),
    )
    .await;
    let mesh_dir = pair._dirs.1.path().join("mesh");
    std::fs::rename(&mesh_dir, pair._dirs.1.path().join("mesh-saved")).unwrap();
    std::fs::write(&mesh_dir, b"not a directory").unwrap();
    match heartbeat_response(&pair).await.body {
        ResponseBody::Error { error } => assert_eq!(error.code, ErrorCode::InternalError.as_i64()),
        other => panic!("expected internal error, got {other:?}"),
    }
}

#[tokio::test]
async fn stalled_artifact_finish_times_out_and_releases_priority_gate() {
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let client_limits = MeshLimits {
        handler_timeout: Duration::from_millis(250),
        ..MeshLimits::default()
    };
    let server_limits = MeshLimits {
        handler_timeout: Duration::from_secs(10),
        ..MeshLimits::default()
    };
    let pair = pair_with_limits(
        client_limits,
        server_limits,
        Arc::new(SlowArtifactHandler(tx)),
    )
    .await;
    let data = vec![7u8; 8 * 1024 * 1024];
    let mut writer = pair
        .client
        .open_artifact(&artifact_header(&data))
        .await
        .unwrap();
    writer.write_all(&data).await.unwrap();
    let result = tokio::time::timeout(Duration::from_secs(5), writer.finish())
        .await
        .unwrap();
    assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
    assert!(rx.recv().await.is_some());
    let response = tokio::time::timeout(
        Duration::from_secs(2),
        pair.client
            .request(WireMethod::AgentHeartbeat, json!({"epoch": 1})),
    )
    .await
    .unwrap();
    assert!(response.is_ok());
}

#[tokio::test]
async fn stalled_notify_times_out_and_recovers_after_peer_resumes() {
    let limits = MeshLimits {
        control_write_timeout: Duration::from_millis(250),
        max_frame_bytes: 16 * 1024 * 1024,
        ..MeshLimits::default()
    };
    let pair = pair(
        limits.clone(),
        Arc::new(TestHandler {
            delay: Duration::ZERO,
        }),
    )
    .await;
    let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = proxy.local_addr().unwrap();
    let destination = pair.listener.local_addr().unwrap();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let (resume_tx, resume_rx) = tokio::sync::oneshot::channel();
    let proxy_task = tokio::spawn(async move {
        let (mut client, _) = proxy.accept().await.unwrap();
        let mut server = tokio::net::TcpStream::connect(destination).await.unwrap();
        ready_tx.send(()).unwrap();
        resume_rx.await.unwrap();
        let _ = tokio::io::copy_bidirectional(&mut client, &mut server).await;
    });
    let client_resolver = StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        "sub-peer".parse().unwrap(),
    )]));
    let server_resolver = StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        "main-peer".parse().unwrap(),
    )]));
    let client = MeshConnection::dial(
        address,
        &client_resolver,
        pair.main_store.clone(),
        limits.clone(),
    )
    .await
    .unwrap();
    ready_rx.await.unwrap();
    let server = MeshConnection::accept(
        &pair.listener,
        ListenPolicy::Loopback,
        &server_resolver,
        pair.sub_store.clone(),
        limits,
    )
    .await
    .unwrap();
    let server_task = tokio::spawn(async move {
        let _ = server
            .serve_inbound(Arc::new(TestHandler {
                delay: Duration::ZERO,
            }))
            .await;
    });
    let error = tokio::time::timeout(
        Duration::from_secs(5),
        client.notify(
            WireMethod::AgentHeartbeat,
            json!({"epoch": pair._guards.0.epoch, "padding": "x".repeat(8 * 1024 * 1024)}),
        ),
    )
    .await
    .unwrap()
    .unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::TimedOut);
    resume_tx.send(()).unwrap();
    let hello = HelloParams {
        protocol_versions: vec![2],
        env_id: "main".into(),
        bot_id: pair._guards.0.bot_id.clone(),
        epoch: pair._guards.0.epoch,
        role: NodeRole::Main,
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        client
            .request(WireMethod::AgentHello, serde_json::to_value(hello).unwrap())
            .await
            .unwrap();
        client
            .notify(
                WireMethod::AgentHeartbeat,
                json!({"epoch": pair._guards.0.epoch}),
            )
            .await
            .unwrap();
    })
    .await
    .unwrap();
    server_task.abort();
    proxy_task.abort();
}
