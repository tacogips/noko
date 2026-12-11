use super::*;
use noko_mesh::{
    bundle::{BundleBinding, BundleCache, BundleHandler, RemoteBundles, WorkflowBundle},
    delegate_sub::{NoWorkspace, SubTaskStore},
    framing::MeshLimits,
    handshake::start_node_epoch,
    node::{SubNodeComponents, build_sub_node},
    outbox::Outbox,
    rpc::{
        DelegateAck, DelegateParams, HelloParams, TopicSandboxCeiling, WorkspaceMode, WorkspaceSpec,
    },
    transport::MeshConnection,
};
use noko_orchestrator::{
    launcher::{DroneSignal, LaunchOutcome, OutputPayload, testing::ScriptedLauncher},
    output_ref::OutputStore,
    receipt::DroneTerminalStatus,
};

struct Capture(tokio::sync::mpsc::UnboundedSender<(WireMethod, Value)>);
impl InboundHandler for Capture {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            let _ = self.0.send((ctx.method, ctx.params));
            Ok(json!({}))
        })
    }
}

#[tokio::test]
async fn fast_drone_pushes_activity_and_progress_over_loopback() {
    let root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&root).unwrap();
    let sub_dir = tempfile::tempdir_in(&root).unwrap();
    let main_guard = start_node_epoch(main_dir.path()).unwrap();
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
    let mesh_db = sub_dir.path().join("mesh/mesh.sqlite");
    let output_root = sub_dir.path().join("private");
    let output_db = output_root.join("orchestrator.sqlite");
    let store = Arc::new(tokio::sync::Mutex::new(
        SubTaskStore::new(noko_mesh::db::open(&mesh_db, &noko_clock::SystemClock).unwrap())
            .unwrap(),
    ));
    let queue = Arc::new(tokio::sync::Mutex::new(
        Outbox::with_defaults(noko_mesh::db::open(&mesh_db, &noko_clock::SystemClock).unwrap())
            .unwrap(),
    ));
    let outputs = Arc::new(tokio::sync::Mutex::new(
        OutputStore::open(
            &output_root,
            noko_orchestrator::db::open(&output_db, &noko_clock::SystemClock).unwrap(),
        )
        .unwrap(),
    ));
    let launcher = Arc::new(ScriptedLauncher::default());
    let output_path = sub_dir.path().join("output");
    std::fs::write(&output_path, b"output").unwrap();
    launcher.scripts.lock().unwrap().push_back((
        vec![DroneSignal::Progress {
            seq: 1,
            step: Some("work".into()),
            elapsed_ms: 3,
        }],
        Ok(LaunchOutcome {
            terminal: DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: 1,
            artifacts: vec![],
            output: OutputPayload {
                media_type: "text/plain".into(),
                path: output_path,
            },
        }),
    ));
    let cache = Arc::new(BundleCache::open(sub_dir.path()).unwrap());
    let components = SubNodeComponents {
        store,
        outputs,
        outbox: queue,
        quota: Arc::new(EmptyQuota),
        caps: Default::default(),
        ceiling: Default::default(),
        max_drones: 1,
        workspace: Arc::new(NoWorkspace),
        cache: cache.clone(),
        redactor: Arc::new(noko_redact::Redactor::new()),
        progress: None,
        bundle: Arc::new(BundleHandler::new(
            sub_dir.path().into(),
            sub_store,
            Arc::new(EmptyCatalog),
            cache,
        )),
        telemetry: Arc::new(Telemetry),
    };
    let (activity, _) = tokio::sync::broadcast::channel(16);
    let sub = build_sub_node(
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
        launcher,
        components,
    )
    .unwrap()
    .with_telemetry_source(Arc::new(EventTelemetry(activity)));
    let (stop, stopped) = oneshot::channel();
    let sub_task = tokio::spawn(sub.run(async {
        let _ = stopped.await;
    }));
    let resolver = StaticPeerResolver(BTreeMap::from([(address.ip(), sub_peer)]));
    let main = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(connection) = MeshConnection::dial(
                address,
                &resolver,
                main_store.clone(),
                MeshLimits::default(),
            )
            .await
            {
                break connection;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let (events, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let serving = {
        let main = main.clone();
        tokio::spawn(async move { main.serve_inbound(Arc::new(Capture(events))).await })
    };
    main.request(
        WireMethod::AgentHello,
        serde_json::to_value(HelloParams {
            protocol_versions: vec![2],
            env_id: "main".into(),
            bot_id: main_guard.bot_id.clone(),
            epoch: main_guard.epoch,
            role: NodeRole::Main,
        })
        .unwrap(),
    )
    .await
    .unwrap();
    let task_id = format!("main/{}", uuid::Uuid::now_v7());
    let bundle = WorkflowBundle {
        workflow: json!({"id":"turn-generate-workflow","nodes":[{"id":"agent","kind":"agent","agentSandbox":"read-only","prompt":"{{variables.prompt}}","agentToolPolicy":{"preset":"none"}}]}),
        payloads: BTreeMap::from([("agent".into(), r#"{"prompt":"hello"}"#.into())]),
    };
    let binding = BundleBinding {
        topic: "topic:test".into(),
        task: task_id.clone(),
        attempt: 1,
    };
    RemoteBundles::new(main_guard.epoch)
        .push_bundle(&main, &binding, &bundle)
        .await
        .unwrap();
    let params = DelegateParams {
        task_id: task_id.clone(),
        attempt_id: 1,
        hop_count: 0,
        topic_id: binding.topic,
        workflow_sha256: bundle.digest().unwrap(),
        params: json!({}),
        required_tags: vec![],
        required_capabilities: vec![],
        required_vendors: vec![],
        policy: TopicSandboxCeiling {
            allowed_executables: None,
            denied_executables: vec![],
            max_tier: None,
        },
        workspace: WorkspaceSpec {
            mode: WorkspaceMode::None,
            base_commit: None,
            has_patch: false,
        },
        wait_user_timeout_s: 1,
        deadline_ms: 10000,
        epoch: main_guard.epoch,
    };
    let ack: DelegateAck = serde_json::from_value(
        main.request(
            WireMethod::DroneDelegate,
            serde_json::to_value(params).unwrap(),
        )
        .await
        .unwrap(),
    )
    .unwrap();
    assert_eq!(ack, DelegateAck::Accepted);
    let (mut start, mut finish, mut progress) = (false, false, false);
    tokio::time::timeout(Duration::from_secs(5), async {
        while !(start && finish && progress) {
            let (method, value) = rx.recv().await.unwrap();
            if method == WireMethod::DroneProgress {
                progress = value["task_id"] == task_id && value["seq"] == 1;
            }
            if method == WireMethod::NodeTelemetry {
                let tasks = value["active_tasks"].as_array().unwrap();
                if tasks.iter().any(|task| task["task_id"] == task_id) {
                    start = true;
                }
                if start && tasks.is_empty() {
                    finish = true;
                }
            }
        }
    })
    .await
    .unwrap();
    let _ = stop.send(());
    sub_task.await.unwrap().unwrap();
    serving.abort();
    let _ = serving.await;
}
