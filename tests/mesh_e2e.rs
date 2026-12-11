use noko_mesh::{
    handshake::HandshakeStore,
    identity::{BoxFuture, ListenPolicy, StaticPeerResolver},
    node::{NodeConfig, NodePeer, build_node},
    rpc::{NodeRole, RpcError, WireMethod},
    transport::{InboundCtx, InboundHandler},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tokio::sync::oneshot;

struct Telemetry;
impl InboundHandler for Telemetry {
    fn handle(&self, ctx: InboundCtx) -> BoxFuture<'_, Result<Value, RpcError>> {
        Box::pin(async move {
            if ctx.method == WireMethod::NodeTelemetry {
                Ok(json!({"node_id":"sub", "role":"Sub", "cpu_utilization":0.0,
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

struct ObservedLauncher(
    noko::composition::drones::LocalDroneLauncher,
    Option<Arc<tokio::sync::Notify>>,
);
impl noko_orchestrator::launcher::DroneLauncher for ObservedLauncher {
    fn launch<'a>(
        &'a self,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        cancellation: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            if let Some(gate) = &self.1 {
                gate.notified().await;
            }
            let result = self.0.launch(plan, sink, cancellation).await;
            if let Err(error) = &result {
                eprintln!("real launcher error: {error}");
            }
            result
        })
    }
    fn answer<'a>(
        &'a self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
        request_id: noko_orchestrator::ids::EscalationRequestId,
        answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        self.0.answer(drone, attempt, request_id, answer)
    }
}

struct QuestionLauncher {
    output: std::path::PathBuf,
    answer: tokio::sync::Mutex<
        Option<tokio::sync::oneshot::Sender<noko_orchestrator::state::EscalationAnswer>>,
    >,
}
impl noko_orchestrator::launcher::DroneLauncher for QuestionLauncher {
    fn launch<'a>(
        &'a self,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        _: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            let (tx, rx) = tokio::sync::oneshot::channel();
            *self.answer.lock().await = Some(tx);
            sink.send(noko_orchestrator::launcher::DroneSignal::Escalation {
                request_id: "018f0000-0000-7000-8000-000000000002".parse().unwrap(),
                kind: noko_orchestrator::state::EscalationKind::Question {
                    prompt: "Proceed?".into(),
                    options: vec![],
                },
            })
            .await
            .map_err(|e| noko_orchestrator::launcher::LaunchError(e.to_string()))?;
            let answer = rx
                .await
                .map_err(|e| noko_orchestrator::launcher::LaunchError(e.to_string()))?;
            std::fs::write(&self.output, serde_json::to_vec(&answer).unwrap()).unwrap();
            Ok(noko_orchestrator::launcher::LaunchOutcome {
                terminal: noko_orchestrator::receipt::DroneTerminalStatus::Completed,
                exit_code: Some(0),
                steps_completed: 1,
                artifacts: vec![],
                output: noko_orchestrator::launcher::OutputPayload {
                    media_type: "application/json".into(),
                    path: self.output.clone(),
                },
            })
        })
    }
    fn answer<'a>(
        &'a self,
        _: noko_orchestrator::ids::DroneId,
        _: noko_orchestrator::ids::AttemptId,
        _: noko_orchestrator::ids::EscalationRequestId,
        answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async move {
            self.answer
                .lock()
                .await
                .take()
                .ok_or_else(|| {
                    noko_orchestrator::launcher::LaunchError("missing pending question".into())
                })?
                .send(answer)
                .map_err(|_| noko_orchestrator::launcher::LaunchError("question closed".into()))
        })
    }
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
struct RealOutboxFactory {
    outputs: Arc<tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>>,
    db_path: std::path::PathBuf,
}
impl noko_mesh::node::SubOutboxFactory for RealOutboxFactory {
    fn create(
        &self,
        connection: noko_mesh::transport::MeshConnection,
    ) -> std::io::Result<Arc<dyn noko_mesh::delegate_sub::SubOutboxTransport>> {
        let db = noko_orchestrator::db::open(&self.db_path, &noko_clock::SystemClock)
            .map_err(std::io::Error::other)?;
        Ok(Arc::new(
            noko_mesh::delegate_sub::MeshSubOutboxTransport::new(
                connection,
                self.outputs.clone(),
                db,
            ),
        ))
    }
}
struct UnusedBuilder;
impl noko_mesh::node::DelegateRequestBuilder for UnusedBuilder {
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

async fn run_delegated_drone(cancel: bool, offline: bool, question: bool) {
    use noko_mesh::{
        bundle::{
            ArtifactBinding, BundleBinding, BundleCache, BundleHandler, RemoteBundles,
            WorkflowBundle,
        },
        delegate_sub::{NoWorkspace, SubTaskStore},
        node::{SubNodeComponents, build_sub_node},
        outbox::Outbox,
        rpc::{DelegateAck, DelegateParams, TopicSandboxCeiling, WorkspaceMode, WorkspaceSpec},
    };
    use noko_orchestrator::output_ref::OutputStore;
    let root = std::path::Path::new("/tmp").canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&root).unwrap();
    let sub_dir = tempfile::tempdir_in(&root).unwrap();
    let bot = noko_bot::schema::open(
        &main_dir.path().join("bot/bot.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    bot.connection().execute_batch("INSERT INTO activity_states VALUES ('main',1,'{}'); INSERT INTO activity_events VALUES ('main',1,1,'{}','ordinary activity',0); INSERT INTO bot_session_epochs VALUES ('main',1,0,NULL,'test','ordinary handover','[]'); INSERT INTO bot_memory VALUES ('main',1,'ordinary memory');").unwrap();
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
    let root = sub_dir.path().canonicalize().unwrap();
    let app_root = root.join("launcher-app");
    std::fs::create_dir(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let ctx = noko::composition::Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: root.clone(),
        cwd: root.clone(),
        app_root,
        executable: root.join("noko"),
    };
    let fixture = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(if cancel {
        "tests/fixtures/orchestration/mesh-stall"
    } else if offline {
        "tests/fixtures/orchestration/mesh-delayed"
    } else {
        "tests/fixtures/orchestration/mesh-complete"
    });
    let gate = Arc::new(tokio::sync::Notify::new());
    let local_launcher = ObservedLauncher(
        noko::composition::drones::LocalDroneLauncher::new(
            ctx,
            root.clone(),
            Some(fixture.join("scenario.json")),
            None,
        ),
        offline.then(|| gate.clone()),
    );
    let launcher: Arc<dyn noko_orchestrator::launcher::DroneLauncher> = if question {
        Arc::new(QuestionLauncher {
            output: root.join("answer.json"),
            answer: Default::default(),
        })
    } else {
        Arc::new(local_launcher)
    };
    let cache = Arc::new(BundleCache::open(sub_dir.path()).unwrap());
    let components = SubNodeComponents {
        store,
        outputs: outputs.clone(),
        outbox: queue.clone(),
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
            cache.clone(),
        )),
        telemetry: Arc::new(Telemetry),
    };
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
        launcher.clone(),
        components,
    )
    .unwrap()
    .with_sub_outbox(
        queue.clone(),
        Arc::new(RealOutboxFactory {
            outputs,
            db_path: output_db,
        }),
    );
    use noko_mesh::delegate_main::{MainDelegator, MainFenceEvent, MainFencePhase, MainFenceStore};
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let drone_id = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
    let task_id = format!("main/{drone_id}");
    let main_mesh_path = main_dir.path().join("mesh/mesh.sqlite");
    let mut fence = MainFenceStore::new(
        noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    fence
        .transition(&task_id, MainFenceEvent::DispatchTo("sub".into()))
        .unwrap();
    let scheduler = noko_mesh::scheduler::MeshScheduler::open(&main_mesh_path).unwrap();
    let delegator = Arc::new(MainDelegator::new(
        "main".parse().unwrap(),
        fence,
        Arc::new(scheduler),
        Arc::new(noko_mesh::delegate_main::NoWorkspace),
    ));
    let main_output_root = main_dir.path().join("private");
    let main_output_db = main_output_root.join("orchestrator.sqlite");
    let main_drones = DroneStore::new(
        noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    main_drones
        .create(&DroneRecord {
            id: drone_id,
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
    let inbox = noko_orchestrator::inbox::Inbox::new(
        noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    drop(inbox);
    let main_outputs = OutputStore::open(
        &main_output_root,
        noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let (signals, mut signal_rx) = tokio::sync::mpsc::unbounded_channel();
    let adapter = Arc::new(noko_mesh::node::MainDelegateAdapter {
        delegator,
        builder: Arc::new(UnusedBuilder),
        handshake: main_store,
        drones: std::sync::Mutex::new(main_drones),
        epoch: 1,
        signals,
        outputs: tokio::sync::Mutex::new(main_outputs),
        result_artifacts: Arc::new(std::sync::Mutex::new(Default::default())),
    });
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
    let main_resolver = Arc::new(StaticPeerResolver(BTreeMap::from([(
        address.ip(),
        sub_peer,
    )])));
    let main = build_node(
        main_config.clone(),
        ListenPolicy::Loopback,
        main_resolver.clone(),
        adapter.clone(),
    )
    .unwrap();
    let epoch = main.epoch();
    let sessions = main.sessions();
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
            if let Some(c) = sessions.read().await.get("sub").cloned() {
                break c;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let bundle = WorkflowBundle {
        workflow: serde_json::from_slice(&std::fs::read(fixture.join("workflow.json")).unwrap())
            .unwrap(),
        payloads: BTreeMap::new(),
    };
    let binding = BundleBinding {
        topic: "topic:test".into(),
        task: task_id.clone(),
        attempt: 1,
    };
    let digest = bundle.digest().unwrap();
    RemoteBundles::new(epoch)
        .push_bundle(&connection, &binding, &bundle)
        .await
        .unwrap();
    let expected = ArtifactBinding {
        digest: digest.clone(),
        peer: "main".into(),
        epoch,
        topic: binding.topic.clone(),
        task: binding.task.clone(),
        attempt: 1,
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        while !cache.published_binding_matches(&expected) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let params = DelegateParams {
        task_id: binding.task,
        attempt_id: 1,
        hop_count: 0,
        topic_id: binding.topic,
        workflow_sha256: digest,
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
        wait_user_timeout_s: 30,
        deadline_ms: 10000,
        epoch,
    };
    let ack = connection
        .request(
            WireMethod::DroneDelegate,
            serde_json::to_value(params).unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_value::<DelegateAck>(ack).unwrap(),
        DelegateAck::Accepted
    );
    MainFenceStore::new(noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap())
        .unwrap()
        .transition(&task_id, MainFenceEvent::AckAccepted("sub".into(), 1))
        .unwrap();
    let (stop_main, main_task) = if offline {
        stop_main.send(()).unwrap();
        main_task.await.unwrap().unwrap();
        gate.notify_one();
        tokio::time::timeout(Duration::from_secs(15), async {
            loop {
                let entries = queue.lock().await.due("main", i64::MAX, 10).unwrap();
                if entries.iter().any(|entry| {
                    entry.key.op == noko_mesh::outbox::OutboxOp::DroneResult
                        && entry.key.task_id == task_id
                }) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        assert!(signal_rx.try_recv().is_err());
        let main = build_node(main_config, ListenPolicy::Loopback, main_resolver, adapter).unwrap();
        let reconnected = main.sessions();
        let (stop, stopped) = oneshot::channel::<()>();
        let task = tokio::spawn(main.run(async {
            let _ = stopped.await;
        }));
        tokio::time::timeout(Duration::from_secs(15), async {
            while !reconnected.read().await.contains_key("sub") {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("main did not reconnect to sub");
        (stop, task)
    } else {
        (stop_main, main_task)
    };
    if question {
        let (_, _, signal) = tokio::time::timeout(Duration::from_secs(10), signal_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(
            signal,
            noko_orchestrator::launcher::DroneSignal::Escalation { .. }
        ));
        let params = noko_mesh::rpc::AnswerParams {
            task_id: task_id.clone(),
            attempt_id: 1,
            request_id: "018f0000-0000-7000-8000-000000000002".into(),
            answer: serde_json::to_value(noko_orchestrator::state::EscalationAnswer::Text(
                "continue".into(),
            ))
            .unwrap(),
            epoch,
        };
        let result = connection
            .request(
                WireMethod::DroneAnswer,
                serde_json::to_value(params).unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            serde_json::from_value::<noko_mesh::rpc::AnswerResult>(result).unwrap(),
            noko_mesh::rpc::AnswerResult::Resolved
        );
        tokio::time::timeout(Duration::from_secs(10), async {
            while !sub_dir.path().join("answer.json").exists() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        let saved: noko_orchestrator::state::EscalationAnswer =
            serde_json::from_slice(&std::fs::read(sub_dir.path().join("answer.json")).unwrap())
                .unwrap();
        assert_eq!(
            saved,
            noko_orchestrator::state::EscalationAnswer::Text("continue".into())
        );
    }
    if cancel {
        let reply = connection
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(noko_mesh::rpc::CancelParams {
                    task_id: task_id.clone(),
                    attempt_id: 1,
                    epoch,
                })
                .unwrap(),
            )
            .await
            .unwrap();
        let result = serde_json::from_value::<noko_mesh::rpc::CancelResult>(reply).unwrap();
        assert!(
            matches!(result, noko_mesh::rpc::CancelResult::CancelAck { .. }),
            "{result:?}"
        );
    }
    let (_, _, signal) = tokio::time::timeout(Duration::from_secs(30), signal_rx.recv())
        .await
        .unwrap()
        .unwrap();
    if cancel {
        assert!(matches!(
            signal,
            noko_orchestrator::launcher::DroneSignal::Event(
                noko_orchestrator::state::DroneEvent::CancelTeardownConfirmed
            )
        ));
    } else {
        assert!(
            matches!(
                signal,
                noko_orchestrator::launcher::DroneSignal::Event(
                    noko_orchestrator::state::DroneEvent::CompleteOk
                )
            ),
            "{signal:?}"
        );
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        while !queue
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
    let fence = MainFenceStore::new(
        noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert_eq!(
        fence.get(&task_id).unwrap().phase,
        MainFencePhase::Terminal("sub".into(), 1)
    );
    let output_db = noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap();
    let count: i64 = output_db
        .connection()
        .query_row("SELECT COUNT(*) FROM outputs", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 1);
    if !cancel && !offline && !question {
        let hash: String = output_db
            .connection()
            .query_row("SELECT sha256 FROM outputs", [], |row| row.get(0))
            .unwrap();
        let body =
            std::fs::read_to_string(main_output_root.join("drones/outputs").join(hash)).unwrap();
        assert!(body.contains("MESH_PRIVATE_OUTPUT_SENTINEL_93821"));
        let sentinel = "%MESH_PRIVATE_OUTPUT_SENTINEL_93821%";
        for sql in [
            "SELECT count(*) FROM activity_states WHERE state_json LIKE ?1",
            "SELECT count(*) FROM activity_events WHERE kind_json LIKE ?1 OR text LIKE ?1",
            "SELECT count(*) FROM bot_session_epochs WHERE reason LIKE ?1 OR handover_digest LIKE ?1 OR active_receipts_json LIKE ?1",
            "SELECT count(*) FROM bot_memory WHERE markdown LIKE ?1",
        ] {
            let matches: i64 = bot
                .connection()
                .query_row(sql, [sentinel], |row| row.get(0))
                .unwrap();
            assert_eq!(matches, 0, "sentinel leaked via {sql}");
        }
        let matches: i64 = output_db
            .connection()
            .query_row(
                "SELECT count(*) FROM inbox WHERE result_json LIKE ?1",
                [sentinel],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(matches, 0);
    }
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    stop_sub.send(()).unwrap();
    sub_task.await.unwrap().unwrap();
}

#[tokio::test]
async fn e2e_delegated_drone_over_loopback_mesh() {
    run_delegated_drone(false, false, false).await;
}

#[tokio::test]
async fn e2e_cancel_remote_drone_confirmed_teardown() {
    run_delegated_drone(true, false, false).await;
}

#[tokio::test]
async fn e2e_sub_offline_result_buffered_and_delivered() {
    run_delegated_drone(false, true, false).await;
}

#[tokio::test]
async fn e2e_remote_answer_roundtrip() {
    run_delegated_drone(false, false, true).await;
}

#[tokio::test]
async fn e2e_main_context_never_contains_output_bytes() {
    run_delegated_drone(false, false, false).await;
}
