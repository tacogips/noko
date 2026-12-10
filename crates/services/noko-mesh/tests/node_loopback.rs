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
#[path = "node_loopback/delegation.rs"]
mod delegation;

#[path = "node_loopback/activity.rs"]
mod activity;
