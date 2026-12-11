use super::*;

pub(super) async fn run(
    main_dir: &std::path::Path,
    fixture: &GitWorkspace,
    adapter: Arc<noko_mesh::node::MainDelegateAdapter>,
    delegator: Arc<noko_mesh::delegate_main::MainDelegator>,
    mut plan: noko_orchestrator::caps::ResolvedLaunchPlan,
    task: String,
) {
    use noko_mesh::{
        bundle::{BundleCache, BundleHandler, WorkflowBundle},
        delegate_sub::SubTaskStore,
        node::{SubNodeComponents, build_sub_node},
        outbox::Outbox,
    };
    use noko_orchestrator::{
        launcher::{RemoteDroneExecutor, testing::ScriptedLauncher},
        output_ref::OutputStore,
    };
    let other = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let other_store = HandshakeStore::open(other.path(), NodeRole::Sub, "other").unwrap();
    other_store
        .enroll_peer("main", &"main-peer".parse().unwrap(), NodeRole::Main)
        .unwrap();
    let main_store = HandshakeStore::open(main_dir, NodeRole::Main, "main").unwrap();
    main_store
        .enroll_peer("other", &"other-peer".parse().unwrap(), NodeRole::Sub)
        .unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    drop(listener);
    let mesh_db = other.path().join("mesh/mesh.sqlite");
    let output_root = other.path().join("private");
    let output_db = output_root.join("orchestrator.sqlite");
    let store = Arc::new(tokio::sync::Mutex::new(
        SubTaskStore::new(noko_mesh::db::open(&mesh_db, &noko_clock::SystemClock).unwrap())
            .unwrap(),
    ));
    let outbox = Arc::new(tokio::sync::Mutex::new(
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
    let cache = Arc::new(BundleCache::open(other.path()).unwrap());
    let launcher = Arc::new(CommittingLauncher(
        Arc::new(ScriptedLauncher::default()),
        Arc::new(tokio::sync::Notify::new()),
    ));
    let components = SubNodeComponents {
        store,
        outputs,
        outbox,
        quota: Arc::new(EmptyQuota),
        caps: Default::default(),
        ceiling: Default::default(),
        max_drones: 1,
        workspace: Arc::new(fixture.importer()),
        cache: cache.clone(),
        redactor: Arc::new(noko_redact::Redactor::new()),
        progress: None,
        bundle: Arc::new(BundleHandler::new(
            other.path().into(),
            other_store,
            Arc::new(EmptyCatalog),
            cache,
        )),
        telemetry: Arc::new(Telemetry),
    };
    let sub = build_sub_node(
        NodeConfig {
            app_root: other.path().into(),
            env_id: "other".into(),
            role: NodeRole::Sub,
            listen: Some(address),
            peers: vec![],
        },
        ListenPolicy::Loopback,
        Arc::new(StaticPeerResolver(BTreeMap::from([(
            address.ip(),
            "main-peer".parse().unwrap(),
        )]))),
        launcher,
        components,
    )
    .unwrap();
    let main = build_node(
        NodeConfig {
            app_root: main_dir.into(),
            env_id: "main".into(),
            role: NodeRole::Main,
            listen: None,
            peers: vec![NodePeer {
                env_id: "other".into(),
                address,
            }],
        },
        ListenPolicy::Loopback,
        Arc::new(StaticPeerResolver(BTreeMap::from([(
            address.ip(),
            "other-peer".parse().unwrap(),
        )]))),
        adapter,
    )
    .unwrap();
    let epoch = main.epoch();
    let sessions = main.sessions();
    let (stop_sub, sub_stop) = oneshot::channel::<()>();
    let (stop_main, main_stop) = oneshot::channel::<()>();
    let sub_task = tokio::spawn(sub.run(async {
        let _ = sub_stop.await;
    }));
    let main_task = tokio::spawn(main.run(async {
        let _ = main_stop.await;
    }));
    let connection = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Some(connection) = sessions.read().await.get("other").cloned() {
                break connection;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let bundle = WorkflowBundle {
        workflow: json!({"id":"turn-generate-workflow","nodes":[{"id":"agent","kind":"agent","agentSandbox":"read-only","prompt":"{{variables.prompt}}","agentToolPolicy":{"preset":"none"}}]}),
        payloads: BTreeMap::from([("agent".into(), r#"{"prompt":"hello"}"#.into())]),
    };
    delegator
        .set_session(
            "other".into(),
            Arc::new(noko_mesh::node::MeshMainSession::new(
                connection.clone(),
                epoch,
                Arc::new(WorkspaceBuilder(bundle)),
            )),
        )
        .unwrap();
    plan.attempt = 2_u64.try_into().unwrap();
    assert!(delegator.delegate(&plan, "other").await.unwrap().accepted);
    let fences = noko_mesh::delegate_main::MainFenceStore::new(
        noko_mesh::db::open(&main_dir.join("mesh/mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert_eq!(
        fences.get(&task).unwrap().phase,
        noko_mesh::delegate_main::MainFencePhase::Active("other".into(), 2)
    );
    let reply = connection
        .request(
            WireMethod::DroneCancel,
            serde_json::to_value(noko_mesh::rpc::CancelParams {
                task_id: task,
                attempt_id: 2,
                epoch,
            })
            .unwrap(),
        )
        .await
        .unwrap();
    assert!(matches!(
        serde_json::from_value::<noko_mesh::rpc::CancelResult>(reply).unwrap(),
        noko_mesh::rpc::CancelResult::CancelAck { .. }
    ));
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    stop_sub.send(()).unwrap();
    sub_task.await.unwrap().unwrap();
}
