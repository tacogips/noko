use noko_mesh::{
    handshake::HandshakeStore,
    identity::{BoxFuture, ListenPolicy, StaticPeerResolver},
    node::{NodeConfig, NodePeer, build_node},
    rpc::{NodeRole, RpcError, WireMethod},
    transport::{InboundCtx, InboundHandler},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::oneshot;

struct TestDelivery(Arc<AtomicUsize>);
impl noko_mesh::delegate_sub::SubOutboxTransport for TestDelivery {
    fn escalate<'a>(
        &'a self,
        _: &'a noko_mesh::outbox::Entry,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::rpc::EscalateResult>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(noko_mesh::rpc::EscalateResult::Received)
        })
    }
    fn result<'a>(
        &'a self,
        _: &'a noko_mesh::outbox::Entry,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::rpc::ResultAck>> {
        Box::pin(async { Ok(noko_mesh::rpc::ResultAck::Committed) })
    }
}
impl noko_mesh::node::SubOutboxFactory for TestDelivery {
    fn create(
        &self,
        _: noko_mesh::transport::MeshConnection,
    ) -> std::io::Result<Arc<dyn noko_mesh::delegate_sub::SubOutboxTransport>> {
        Ok(Arc::new(TestDelivery(self.0.clone())))
    }
}

struct EventTelemetry(tokio::sync::broadcast::Sender<noko_mesh::rpc::NodeTelemetry>);
impl noko_mesh::node::TelemetrySource for EventTelemetry {
    fn snapshot(
        &self,
        epoch: u64,
    ) -> BoxFuture<'_, std::io::Result<noko_mesh::rpc::NodeTelemetry>> {
        Box::pin(async move { Ok(test_telemetry(epoch, 0)) })
    }
    fn activity_events(
        &self,
    ) -> Option<tokio::sync::broadcast::Receiver<noko_mesh::rpc::NodeTelemetry>> {
        Some(self.0.subscribe())
    }
}
fn test_telemetry(epoch: u64, active: u64) -> noko_mesh::rpc::NodeTelemetry {
    serde_json::from_value(json!({"node_id":"sub", "role":"sub", "cpu_utilization":0.0,
        "memory_free_mib":100, "disk_free_mib":100, "active_drones":active,
        "max_drones":1, "delegatable_tags":[], "capability_tags":[],
        "toolchains":[], "ai_quotas":[], "workflow_catalog_digest":"",
        "active_tasks":[], "epoch":epoch}))
    .unwrap()
}

struct Telemetry;
impl InboundHandler for Telemetry {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            if ctx.method == WireMethod::NodeTelemetry {
                Ok(json!({"node_id":"sub", "role":"sub", "cpu_utilization":0.0,
                    "memory_free_mib":100, "disk_free_mib":100, "active_drones":0,
                    "max_drones":1, "delegatable_tags":[], "capability_tags":[],
                    "toolchains":[], "ai_quotas":[], "workflow_catalog_digest":"",
                    "active_tasks":[], "epoch":1}))
            } else {
                Ok(json!({}))
            }
        })
    }
}

#[tokio::test]
async fn main_sub_handshake_and_telemetry_over_loopback() {
    let temp_root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&temp_root).unwrap();
    let sub_dir = tempfile::tempdir_in(&temp_root).unwrap();
    let main_store = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
    let sub_store = HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    let sub_peer = "sub-peer".parse().unwrap();
    main_store
        .enroll_peer("sub", &sub_peer, NodeRole::Sub)
        .unwrap();
    sub_store
        .enroll_peer("main", &main_peer, NodeRole::Main)
        .unwrap();
    let reservation = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = reservation.local_addr().unwrap();
    drop(reservation);
    let db = noko_mesh::db::open(
        &sub_dir.path().join("mesh/mesh.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    let mut queue = noko_mesh::outbox::Outbox::with_defaults(db).unwrap();
    queue
        .enqueue(&noko_mesh::outbox::Entry::new(
            noko_mesh::outbox::OutboxKey {
                target_env: "main".into(),
                task_id: "task".into(),
                attempt_id: "1".into(),
                op: noko_mesh::outbox::OutboxOp::DroneEscalate,
                request_id: "request".into(),
            },
            "{}".into(),
            0,
        ))
        .unwrap();
    let queue = Arc::new(tokio::sync::Mutex::new(queue));
    let delivered = Arc::new(AtomicUsize::new(0));
    let (activity, _) = tokio::sync::broadcast::channel(16);
    let sub = build_node(
        NodeConfig {
            app_root: sub_dir.path().into(),
            env_id: "sub".into(),
            role: NodeRole::Sub,
            listen: Some(address),
            peers: vec![],
        },
        ListenPolicy::Loopback,
        Arc::new(StaticPeerResolver(BTreeMap::from([(
            address.ip(),
            main_peer,
        )]))),
        Arc::new(Telemetry),
    )
    .unwrap()
    .with_sub_outbox(queue.clone(), Arc::new(TestDelivery(delivered.clone())))
    .with_telemetry_source(Arc::new(EventTelemetry(activity.clone())));
    let main = build_node(
        NodeConfig {
            app_root: main_dir.path().into(),
            env_id: "main".into(),
            role: NodeRole::Main,
            listen: None,
            peers: vec![NodePeer {
                env_id: "sub".into(),
                address,
            }],
        },
        ListenPolicy::Loopback,
        Arc::new(StaticPeerResolver(BTreeMap::from([(
            address.ip(),
            sub_peer,
        )]))),
        Arc::new(Telemetry),
    )
    .unwrap();
    let epoch = main.epoch();
    let sessions = main.sessions();
    let telemetry_cache = main.telemetry();
    let (stop_sub, sub_stopped) = oneshot::channel::<()>();
    let (stop_main, main_stopped) = oneshot::channel::<()>();
    let sub_task = tokio::spawn(sub.run(async {
        let _ = sub_stopped.await;
    }));
    let main_task = tokio::spawn(main.run(async {
        let _ = main_stopped.await;
    }));
    let connection = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Some(connection) = sessions.read().await.get("sub").cloned() {
                break connection;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let telemetry = connection
        .request(WireMethod::NodeTelemetry, json!({"epoch": epoch}))
        .await
        .unwrap();
    assert_eq!(telemetry["node_id"], "sub");
    activity.send(test_telemetry(1, 1)).unwrap();
    tokio::time::timeout(Duration::from_millis(800), async {
        loop {
            if telemetry_cache
                .read()
                .await
                .get("sub")
                .and_then(|v| v["active_drones"].as_u64())
                == Some(1)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    activity.send(test_telemetry(1, 0)).unwrap();
    tokio::time::timeout(Duration::from_millis(800), async {
        loop {
            if telemetry_cache
                .read()
                .await
                .get("sub")
                .and_then(|v| v["active_drones"].as_u64())
                == Some(0)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        while delivered.load(Ordering::SeqCst) == 0
            || !queue
                .lock()
                .await
                .due("main", i64::MAX, 10)
                .unwrap()
                .is_empty()
        {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert!(
        queue
            .lock()
            .await
            .due("main", i64::MAX, 10)
            .unwrap()
            .is_empty()
    );
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let db = noko_mesh::db::open(
                &main_dir.path().join("mesh/mesh.sqlite"),
                &noko_clock::SystemClock,
            )
            .unwrap();
            let cache = noko_mesh::telemetry::TelemetryCache::new(db).unwrap();
            if cache.get("sub").unwrap().is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    stop_sub.send(()).unwrap();
    sub_task.await.unwrap().unwrap();
}

#[test]
fn sub_restart_increments_epoch_and_fences_old_session() {
    use noko_mesh::{
        framing::StreamClass,
        handshake::start_node_epoch,
        ingress::{ConnPhase, RpcDispatch, dispatch_rpc},
        rpc::HelloParams,
    };
    let root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&root).unwrap();
    let sub_dir = tempfile::tempdir_in(&root).unwrap();
    let _main_epoch = start_node_epoch(main_dir.path()).unwrap();
    let store = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
    let peer = "sub-peer".parse().unwrap();
    store.enroll_peer("sub", &peer, NodeRole::Sub).unwrap();
    let config = NodeConfig {
        app_root: sub_dir.path().into(),
        env_id: "sub".into(),
        role: NodeRole::Sub,
        listen: Some("127.0.0.1:0".parse().unwrap()),
        peers: vec![],
    };
    let resolver = Arc::new(StaticPeerResolver(BTreeMap::new()));
    let first = build_node(
        config.clone(),
        ListenPolicy::Loopback,
        resolver.clone(),
        Arc::new(Telemetry),
    )
    .unwrap();
    let first_epoch = first.epoch();
    // Read the bot ID from the durable node record through the same hello store used by transport.
    let first_db =
        noko_mesh::handshake::HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    first_db
        .enroll_peer("main", &main_peer, NodeRole::Main)
        .unwrap();
    let (_, first_reply) = first_db
        .handle_hello(
            &ConnPhase::Unauthenticated,
            &main_peer,
            &HelloParams {
                protocol_versions: vec![2],
                env_id: "main".into(),
                bot_id: "main-bot".into(),
                epoch: 1,
                role: NodeRole::Main,
            },
        )
        .unwrap();
    let first_hello = HelloParams {
        protocol_versions: vec![2],
        env_id: "sub".into(),
        bot_id: first_reply.bot_id,
        epoch: first_epoch,
        role: NodeRole::Sub,
    };
    let (old, _) = store
        .handle_hello(&ConnPhase::Unauthenticated, &peer, &first_hello)
        .unwrap();
    drop(first);
    let second = build_node(
        config,
        ListenPolicy::Loopback,
        resolver,
        Arc::new(Telemetry),
    )
    .unwrap();
    assert_eq!(second.epoch(), first_epoch + 1);
    let (_, second_reply) = first_db
        .handle_hello(
            &ConnPhase::Unauthenticated,
            &main_peer,
            &HelloParams {
                protocol_versions: vec![2],
                env_id: "main".into(),
                bot_id: "main-bot".into(),
                epoch: 1,
                role: NodeRole::Main,
            },
        )
        .unwrap();
    let next = HelloParams {
        epoch: second.epoch(),
        bot_id: second_reply.bot_id,
        ..first_hello
    };
    store
        .handle_hello(&ConnPhase::Unauthenticated, &peer, &next)
        .unwrap();
    let binding = store.binding("sub").unwrap().unwrap();
    assert_eq!(
        dispatch_rpc(
            1024,
            &binding,
            &old,
            StreamClass::Control,
            1,
            WireMethod::AgentHeartbeat
        ),
        RpcDispatch::RejectedStaleSession
    );
}

struct ResultSink(Arc<AtomicUsize>);
impl InboundHandler for ResultSink {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            if ctx.method == WireMethod::DroneResult {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(serde_json::to_value(noko_mesh::rpc::ResultAck::Committed).unwrap())
            } else {
                Ok(json!({}))
            }
        })
    }
}
struct NetworkDelivery(noko_mesh::transport::MeshConnection);
impl noko_mesh::delegate_sub::SubOutboxTransport for NetworkDelivery {
    fn escalate<'a>(
        &'a self,
        _: &'a noko_mesh::outbox::Entry,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::rpc::EscalateResult>> {
        Box::pin(async { Err(std::io::Error::other("unexpected escalation")) })
    }
    fn result<'a>(
        &'a self,
        entry: &'a noko_mesh::outbox::Entry,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::rpc::ResultAck>> {
        Box::pin(async move {
            let payload =
                serde_json::from_str(&entry.payload_json).map_err(std::io::Error::other)?;
            let reply = self.0.request(WireMethod::DroneResult, payload).await?;
            serde_json::from_value(reply).map_err(std::io::Error::other)
        })
    }
}
struct NetworkFactory;
impl noko_mesh::node::SubOutboxFactory for NetworkFactory {
    fn create(
        &self,
        connection: noko_mesh::transport::MeshConnection,
    ) -> std::io::Result<Arc<dyn noko_mesh::delegate_sub::SubOutboxTransport>> {
        Ok(Arc::new(NetworkDelivery(connection)))
    }
}

#[tokio::test]
async fn main_offline_sub_buffers_result_then_delivers() {
    use noko_mesh::outbox::{Entry, Outbox, OutboxKey, OutboxOp};
    let root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&root).unwrap();
    let sub_dir = tempfile::tempdir_in(&root).unwrap();
    let main_store = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
    let sub_store = HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
    let main_peer = "main-peer".parse().unwrap();
    let sub_peer = "sub-peer".parse().unwrap();
    main_store
        .enroll_peer("sub", &sub_peer, NodeRole::Sub)
        .unwrap();
    sub_store
        .enroll_peer("main", &main_peer, NodeRole::Main)
        .unwrap();
    let reservation = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = reservation.local_addr().unwrap();
    drop(reservation);
    let queue = Arc::new(tokio::sync::Mutex::new(
        Outbox::with_defaults(
            noko_mesh::db::open(
                &sub_dir.path().join("mesh/mesh.sqlite"),
                &noko_clock::SystemClock,
            )
            .unwrap(),
        )
        .unwrap(),
    ));
    let sub = build_node(
        NodeConfig {
            app_root: sub_dir.path().into(),
            env_id: "sub".into(),
            role: NodeRole::Sub,
            listen: Some(address),
            peers: vec![],
        },
        ListenPolicy::Loopback,
        Arc::new(StaticPeerResolver(BTreeMap::from([(
            address.ip(),
            main_peer,
        )]))),
        Arc::new(Telemetry),
    )
    .unwrap()
    .with_sub_outbox(queue.clone(), Arc::new(NetworkFactory));
    let delivered = Arc::new(AtomicUsize::new(0));
    let main_config = NodeConfig {
        app_root: main_dir.path().into(),
        env_id: "main".into(),
        role: NodeRole::Main,
        listen: None,
        peers: vec![NodePeer {
            env_id: "sub".into(),
            address,
        }],
    };
    let resolver = Arc::new(StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        sub_peer,
    )])));
    let (stop_sub, sub_stopped) = oneshot::channel::<()>();
    let sub_task = tokio::spawn(sub.run(async {
        let _ = sub_stopped.await;
    }));
    let main = build_node(
        main_config.clone(),
        ListenPolicy::Loopback,
        resolver.clone(),
        Arc::new(ResultSink(delivered.clone())),
    )
    .unwrap();
    let sessions = main.sessions();
    let (stop_main, main_stopped) = oneshot::channel::<()>();
    let main_task = tokio::spawn(main.run(async {
        let _ = main_stopped.await;
    }));
    tokio::time::timeout(Duration::from_secs(10), async {
        while sessions.read().await.get("sub").is_none() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    queue
        .lock()
        .await
        .enqueue(&Entry::new(
            OutboxKey {
                target_env: "main".into(),
                task_id: "task".into(),
                attempt_id: "1".into(),
                op: OutboxOp::DroneResult,
                request_id: "result".into(),
            },
            json!({"result":"completed", "epoch":1}).to_string(),
            0,
        ))
        .unwrap();
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(delivered.load(Ordering::SeqCst), 0);
    assert_eq!(
        queue.lock().await.due("main", i64::MAX, 10).unwrap().len(),
        1
    );
    let main = build_node(
        main_config,
        ListenPolicy::Loopback,
        resolver,
        Arc::new(ResultSink(delivered.clone())),
    )
    .unwrap();
    let new_sessions = main.sessions();
    let (stop_main, main_stopped) = oneshot::channel::<()>();
    let main_task = tokio::spawn(main.run(async {
        let _ = main_stopped.await;
    }));
    let delivery_wait = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if delivered.load(Ordering::SeqCst) == 1
                && queue
                    .lock()
                    .await
                    .due("main", i64::MAX, 10)
                    .unwrap()
                    .is_empty()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(
        delivery_wait.is_ok(),
        "delivery timed out: deliveries={}, ready={}, queue_available={}",
        delivered.load(Ordering::SeqCst),
        new_sessions.read().await.contains_key("sub"),
        queue.try_lock().is_ok()
    );
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(delivered.load(Ordering::SeqCst), 1);
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    stop_sub.send(()).unwrap();
    sub_task.await.unwrap().unwrap();
}

struct EmptyQuota;
impl noko_mesh::telemetry::QuotaProbe for EmptyQuota {
    fn quotas(&self) -> noko_mesh::telemetry::BoxFuture<'_, Vec<noko_mesh::rpc::AiQuotaHeadroom>> {
        Box::pin(async { vec![] })
    }
}
struct EmptyCatalog;
impl noko_orchestrator::launcher::WorkflowCatalogPort for EmptyCatalog {
    fn list(&self) -> Vec<noko_orchestrator::launcher::CatalogEntry> {
        vec![]
    }
    fn load(&self, _: &str) -> Option<(Value, String)> {
        None
    }
}
struct PausedExporter {
    inner: noko_mesh::sync::BundleExporter,
    entered: Arc<tokio::sync::Notify>,
    resume: Arc<tokio::sync::Notify>,
}
struct FailOnceExporter {
    root: std::path::PathBuf,
    calls: AtomicUsize,
}
impl noko_mesh::delegate_main::WorkspaceExporter for FailOnceExporter {
    fn export<'a>(
        &'a self,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::delegate_main::WorkspaceArtifacts>> {
        Box::pin(async { Err(std::io::Error::other("unused")) })
    }
    fn stage_result(&self, bytes: &[u8]) -> std::io::Result<std::path::PathBuf> {
        let path = self.root.join(format!("patch-{}", uuid::Uuid::now_v7()));
        std::fs::write(&path, bytes)?;
        Ok(path)
    }
    fn import_result<'a>(
        &'a self,
        _: &'a str,
        _: &'a std::path::Path,
    ) -> BoxFuture<'a, std::io::Result<()>> {
        Box::pin(async move {
            if self.calls.fetch_add(1, Ordering::SeqCst) == 0 {
                Err(std::io::Error::other("injected pre-commit import failure"))
            } else {
                Ok(())
            }
        })
    }
}
struct UnusedResultBuilder;
impl noko_mesh::node::DelegateRequestBuilder for UnusedResultBuilder {
    fn build(
        &self,
        _: &str,
        _: &noko_orchestrator::caps::ResolvedLaunchPlan,
        _: &noko_mesh::delegate_main::WorkspaceArtifacts,
        _: u64,
    ) -> std::io::Result<(
        noko_mesh::bundle::WorkflowBundle,
        noko_mesh::rpc::DelegateParams,
    )> {
        Err(std::io::Error::other("unused"))
    }
}

#[tokio::test]
async fn pre_commit_failure_preserves_staged_artifacts_and_retries_cleanly() {
    use noko_mesh::{
        delegate_main::{MainDelegator, MainFenceEvent, MainFenceStore},
        framing::{ArtifactHeader, ArtifactPurpose, StreamClass},
        ingress::ConnPhase,
        node::{MainDelegateAdapter, artifact_staging},
        rpc::{DelegatedReceipt, ResultAck, ResultParams},
    };
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        output_ref::OutputStore,
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let handshake = HandshakeStore::open(&root, NodeRole::Main, "main").unwrap();
    handshake
        .enroll_peer("sub", &"sub-peer".parse().unwrap(), NodeRole::Sub)
        .unwrap();
    let mesh_path = root.join("mesh/mesh.sqlite");
    let mesh_db = noko_mesh::db::open(&mesh_path, &noko_clock::SystemClock).unwrap();
    mesh_db
        .connection()
        .execute(
            "UPDATE peer_bindings SET active_bot='bot', known_epoch=1 WHERE env_id='sub'",
            [],
        )
        .unwrap();
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    let task = format!("main/{drone}");
    let mut fences = MainFenceStore::new(mesh_db).unwrap();
    fences
        .transition(&task, MainFenceEvent::DispatchTo("sub".into()))
        .unwrap();
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let exporter = Arc::new(FailOnceExporter {
        root: dir.path().into(),
        calls: AtomicUsize::new(0),
    });
    let delegator = MainDelegator::new(
        "main".parse().unwrap(),
        fences,
        Arc::new(scheduler),
        exporter.clone(),
    );
    let output_db = root.join("orchestrator.sqlite");
    let drones = DroneStore::new(
        noko_orchestrator::db::open(&output_db, &noko_clock::SystemClock).unwrap(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    drones
        .create(&DroneRecord {
            id: drone,
            topic: "topic:test".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state: DroneState::Running,
            placement: Placement::Remote {
                env_id: "sub".into(),
            },
            origin: WorkflowOrigin::Registered,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .unwrap();
    let outputs = OutputStore::open(
        &root,
        noko_orchestrator::db::open(&output_db, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let (signals, mut receiver) = tokio::sync::mpsc::unbounded_channel();
    let adapter = MainDelegateAdapter {
        delegator: Arc::new(delegator),
        builder: Arc::new(UnusedResultBuilder),
        handshake,
        drones: std::sync::Mutex::new(drones),
        epoch: 1,
        signals,
        outputs: tokio::sync::Mutex::new(outputs),
        result_artifacts: Arc::new(std::sync::Mutex::new(Default::default())),
    };
    let make_header = |purpose, bytes: &[u8]| ArtifactHeader {
        purpose,
        task_id: task.clone(),
        attempt_id: 1,
        sha256: ring::digest::digest(&ring::digest::SHA256, bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
        byte_len: bytes.len() as u64,
        media_type: "text/plain".into(),
    };
    let output = make_header(ArtifactPurpose::Output, b"abc");
    let patch = make_header(ArtifactPurpose::Patch, b"patch");
    for (kind, header, bytes) in [(0, &output, &b"abc"[..]), (1, &patch, &b"patch"[..])] {
        artifact_staging::receive(
            &adapter.result_artifacts,
            ("sub".into(), 1, task.clone(), 1, kind),
            header.clone(),
            bytes,
        )
        .await
        .unwrap();
    }
    let params = ResultParams {
        task_id: task,
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output,
        patch: Some(patch),
        epoch: 1,
    };
    let request = || InboundCtx {
        connection_id: uuid::Uuid::now_v7(),
        session: ConnPhase::Ready {
            version: 2,
            peer_env: "sub".into(),
            peer_bot: "bot".into(),
            peer_epoch: 1,
        },
        class: StreamClass::Task,
        method: WireMethod::DroneResult,
        params: serde_json::to_value(&params).unwrap(),
        artifact: None,
    };
    assert!(adapter.handle(request()).await.is_err());
    assert_eq!(exporter.calls.load(Ordering::SeqCst), 1);
    assert!(receiver.try_recv().is_err());
    let mut lengths = adapter.result_artifacts.lock().unwrap().staged_lengths();
    lengths.sort_unstable();
    assert_eq!(lengths, vec![3, 5]);
    adapter
        .result_artifacts
        .lock()
        .unwrap()
        .set_max_artifact_bytes(8)
        .unwrap();
    let ack = adapter.handle(request()).await.unwrap();
    assert_eq!(exporter.calls.load(Ordering::SeqCst), 2);
    assert_eq!(
        serde_json::from_value::<ResultAck>(ack).unwrap(),
        ResultAck::Committed
    );
    assert!(matches!(
        receiver.recv().await.unwrap().2,
        noko_orchestrator::launcher::DroneSignal::Event(
            noko_orchestrator::state::DroneEvent::CompleteOk
        )
    ));
    assert!(receiver.try_recv().is_err());
    let mut staging = adapter.result_artifacts.lock().unwrap();
    assert!(staging.is_empty());
    staging.set_max_artifact_bytes(0).unwrap();
}
async fn finish_second_result_during_pause(
    adapter: &noko_mesh::node::MainDelegateAdapter,
    mesh_path: &std::path::Path,
    resume: &tokio::sync::Notify,
) {
    use noko_mesh::{
        delegate_main::{MainFenceEvent, MainFenceStore},
        framing::{ArtifactHeader, ArtifactPurpose, StreamClass},
        ingress::ConnPhase,
        rpc::{DelegatedReceipt, ResultAck, ResultParams},
    };
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        state::{DroneRecord, DroneState, Placement},
    };
    use std::future::Future;
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    let task = format!("main/{drone}");
    adapter
        .drones
        .lock()
        .unwrap()
        .create(&DroneRecord {
            id: drone,
            topic: "topic:test".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state: DroneState::Running,
            placement: Placement::Remote {
                env_id: "sub".into(),
            },
            origin: WorkflowOrigin::Registered,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .unwrap();
    MainFenceStore::new(noko_mesh::db::open(mesh_path, &noko_clock::SystemClock).unwrap())
        .unwrap()
        .transition(&task, MainFenceEvent::DispatchTo("sub".into()))
        .unwrap();
    let binding = adapter.handshake.binding("sub").unwrap().unwrap();
    let bytes = b"other output";
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let header = ArtifactHeader {
        purpose: ArtifactPurpose::Output,
        task_id: task.clone(),
        attempt_id: 1,
        sha256: digest.as_ref().iter().map(|b| format!("{b:02x}")).collect(),
        byte_len: bytes.len() as u64,
        media_type: "text/plain".into(),
    };
    tokio::time::timeout(
        Duration::from_secs(2),
        noko_mesh::node::artifact_staging::receive(
            &adapter.result_artifacts,
            ("sub".into(), binding.known_epoch, task.clone(), 1, 0),
            header.clone(),
            &bytes[..],
        ),
    )
    .await
    .unwrap()
    .unwrap();
    let params = ResultParams {
        task_id: task,
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output: header,
        patch: None,
        epoch: binding.known_epoch,
    };
    let ctx = InboundCtx {
        connection_id: uuid::Uuid::now_v7(),
        session: ConnPhase::Ready {
            version: 2,
            peer_env: "sub".into(),
            peer_bot: binding.active_bot.unwrap(),
            peer_epoch: binding.known_epoch,
        },
        class: StreamClass::Task,
        method: WireMethod::DroneResult,
        params: serde_json::to_value(params).unwrap(),
        artifact: None,
    };
    let result = adapter.handle(ctx);
    tokio::pin!(result);
    assert!(
        std::future::poll_fn(|cx| std::task::Poll::Ready(result.as_mut().poll(cx).is_pending()))
            .await
    );
    resume.notify_one();
    let value = tokio::time::timeout(Duration::from_secs(10), result)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        serde_json::from_value::<ResultAck>(value).unwrap(),
        ResultAck::Committed
    );
}
impl noko_mesh::delegate_main::WorkspaceExporter for PausedExporter {
    fn export<'a>(
        &'a self,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::delegate_main::WorkspaceArtifacts>> {
        self.inner.export(plan)
    }
    fn stage_result(&self, bytes: &[u8]) -> std::io::Result<std::path::PathBuf> {
        self.inner.stage_result(bytes)
    }
    fn import_result<'a>(
        &'a self,
        task: &'a str,
        path: &'a std::path::Path,
    ) -> BoxFuture<'a, std::io::Result<()>> {
        Box::pin(async move {
            self.entered.notify_one();
            self.resume.notified().await;
            self.inner.import_result(task, path).await
        })
    }
}
#[path = "node_loopback/delegation.rs"]
mod delegation;

#[path = "node_loopback/activity.rs"]
mod activity;

#[path = "node_loopback/result_overlap.rs"]
mod result_overlap;
