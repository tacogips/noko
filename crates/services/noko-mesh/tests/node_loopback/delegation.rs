use super::*;

struct RealOutboxFactory {
    outputs: Arc<tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>>,
    db_path: std::path::PathBuf,
    workspace: Arc<dyn noko_mesh::delegate_sub::WorkspaceImporter>,
    acknowledgements: Arc<std::sync::Mutex<Vec<noko_mesh::rpc::ResultAck>>>,
    lose_ack: bool,
}
impl noko_mesh::node::SubOutboxFactory for RealOutboxFactory {
    fn create(
        &self,
        connection: noko_mesh::transport::MeshConnection,
    ) -> std::io::Result<Arc<dyn noko_mesh::delegate_sub::SubOutboxTransport>> {
        let db = noko_orchestrator::db::open(&self.db_path, &noko_clock::SystemClock)
            .map_err(std::io::Error::other)?;
        Ok(Arc::new(LoseFirstResultAck {
            acknowledgements: self.acknowledgements.clone(),
            lose_ack: self.lose_ack,
            inner: noko_mesh::delegate_sub::MeshSubOutboxTransport::new(
                connection,
                self.outputs.clone(),
                db,
            )
            .with_workspace(self.workspace.clone()),
        }))
    }
}
struct LoseFirstResultAck {
    inner: noko_mesh::delegate_sub::MeshSubOutboxTransport,
    acknowledgements: Arc<std::sync::Mutex<Vec<noko_mesh::rpc::ResultAck>>>,
    lose_ack: bool,
}
impl noko_mesh::delegate_sub::SubOutboxTransport for LoseFirstResultAck {
    fn escalate<'a>(
        &'a self,
        entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::EscalateResult>> {
        self.inner.escalate(entry)
    }
    fn result<'a>(
        &'a self,
        entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::ResultAck>> {
        Box::pin(async move {
            let ack = self.inner.result(entry).await?;
            let mut seen = self.acknowledgements.lock().unwrap();
            seen.push(ack.clone());
            if self.lose_ack && seen.len() == 1 {
                Err(std::io::Error::other(
                    "simulated lost result acknowledgement",
                ))
            } else {
                Ok(ack)
            }
        })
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

#[tokio::test]
async fn delegated_drone_end_to_end_loopback() {
    run_workspace_scenario(false, false, false, false).await;
}

#[tokio::test]
async fn reconnect_after_grace_cancels_over_loopback() {
    run_workspace_scenario(true, false, false, false).await;
}

#[tokio::test]
async fn missing_delegate_is_fenced_over_loopback() {
    run_workspace_scenario(false, true, false, false).await;
}

#[tokio::test]
async fn outbox_retries_after_post_commit_reservation_failure() {
    run_workspace_scenario(false, false, true, false).await;
}

#[tokio::test]
async fn staging_remains_available_during_commit() {
    run_workspace_scenario(false, false, false, true).await;
}

async fn run_workspace_scenario(
    reconnect: bool,
    drop_request: bool,
    fail_release: bool,
    pause_commit: bool,
) {
    use noko_mesh::delegate_main::MainSession;
    use noko_mesh::{
        bundle::{ArtifactBinding, BundleBinding, BundleCache, BundleHandler, WorkflowBundle},
        delegate_sub::SubTaskStore,
        node::{SubNodeComponents, build_sub_node},
        outbox::Outbox,
    };
    use noko_orchestrator::{
        launcher::{LaunchOutcome, OutputPayload, testing::ScriptedLauncher},
        output_ref::OutputStore,
        receipt::DroneTerminalStatus,
    };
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
    let scripted = Arc::new(ScriptedLauncher::default());
    let release = Arc::new(tokio::sync::Notify::new());
    let launcher = Arc::new(CommittingLauncher(scripted.clone(), release.clone()));
    let fixture = GitWorkspace::new();
    let output_path = sub_dir.path().join("scripted-output");
    std::fs::write(&output_path, b"delegated output").unwrap();
    scripted.scripts.lock().unwrap().push_back((
        vec![noko_orchestrator::launcher::DroneSignal::Progress {
            seq: 1,
            step: Some("work".into()),
            elapsed_ms: 5,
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
    let workspace_importer = Arc::new(fixture.importer());
    let components = SubNodeComponents {
        store,
        outputs: outputs.clone(),
        outbox: queue.clone(),
        quota: Arc::new(EmptyQuota),
        caps: Default::default(),
        ceiling: Default::default(),
        max_drones: 1,
        workspace: workspace_importer.clone(),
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
    let acknowledgements = Arc::new(std::sync::Mutex::new(Vec::new()));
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
            workspace: workspace_importer,
            acknowledgements: acknowledgements.clone(),
            lose_ack: !fail_release,
        }),
    );
    use noko_mesh::delegate_main::{MainDelegator, MainFenceEvent, MainFencePhase, MainFenceStore};
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let drone_id = uuid::Uuid::now_v7().try_into().unwrap();
    let task_id = format!("main/{drone_id}");
    let main_mesh_path = main_dir.path().join("mesh/mesh.sqlite");
    let mut fence = MainFenceStore::new(
        noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    fence
        .transition(&task_id, MainFenceEvent::DispatchTo("sub".into()))
        .unwrap();
    let reservation_db = main_dir.path().join("reservations.sqlite");
    let scheduler = noko_mesh::scheduler::MeshScheduler::new(
        rusqlite::Connection::open(&reservation_db).unwrap(),
    )
    .unwrap();
    if drop_request {
        scheduler
            .reserve("sub", &task_id, i64::MAX - 60_000)
            .unwrap();
    }
    let entered = Arc::new(tokio::sync::Notify::new());
    let resume = Arc::new(tokio::sync::Notify::new());
    let exporter: Arc<dyn noko_mesh::delegate_main::WorkspaceExporter> = if pause_commit {
        Arc::new(PausedExporter {
            inner: fixture.exporter(),
            entered: entered.clone(),
            resume: resume.clone(),
        })
    } else {
        Arc::new(fixture.exporter())
    };
    let delegator = Arc::new(MainDelegator::new(
        "main".parse().unwrap(),
        fence,
        Arc::new(scheduler),
        exporter,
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
    let main_outputs = OutputStore::open(
        &main_output_root,
        noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let (signals, mut signal_rx) = tokio::sync::mpsc::unbounded_channel();
    let adapter = Arc::new(noko_mesh::node::MainDelegateAdapter {
        delegator: delegator.clone(),
        builder: Arc::new(UnusedBuilder),
        handshake: main_store,
        drones: std::sync::Mutex::new(main_drones),
        epoch: 1,
        signals,
        outputs: tokio::sync::Mutex::new(main_outputs),
        result_artifacts: Arc::new(std::sync::Mutex::new(Default::default())),
    });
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
        workflow: json!({"id":"turn-generate-workflow","nodes":[{"id":"agent","kind":"agent","agentSandbox":"read-only","prompt":"{{variables.prompt}}","agentToolPolicy":{"preset":"none"}}]}),
        payloads: BTreeMap::from([("agent".into(), r#"{"prompt":"hello"}"#.into())]),
    };
    let binding = BundleBinding {
        topic: "topic:test".into(),
        task: task_id.clone(),
        attempt: 1,
    };
    let digest = bundle.digest().unwrap();
    let plan = fixture.plan(drone_id);
    let workspace = noko_mesh::delegate_main::WorkspaceExporter::export(&fixture.exporter(), &plan)
        .await
        .unwrap();
    assert!(workspace.bundle_path.is_some());
    assert!(workspace.patch_path.is_some());
    let builder = Arc::new(WorkspaceBuilder(bundle));
    let session = Arc::new(LoseDelegateAcks {
        inner: noko_mesh::node::MeshMainSession::new(connection.clone(), epoch, builder),
        calls: std::sync::atomic::AtomicUsize::new(0),
        drop_request,
    });
    delegator
        .set_session("sub".into(), session.clone())
        .unwrap();
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    assert!(delegator.delegate(&plan, "sub").await.is_err());
    assert_eq!(session.calls.load(std::sync::atomic::Ordering::SeqCst), 3);
    assert!(delegator.delegate(&plan, "other").await.is_err());
    let pending = MainFenceStore::new(
        noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap()
    .get(&task_id)
    .unwrap();
    assert_eq!(pending.phase, MainFencePhase::PendingAck("sub".into(), 1));
    assert_eq!(pending.next_attempt_id, 2);
    if drop_request {
        assert_eq!(
            delegator.query_attempt(drone_id, plan.attempt).await,
            noko_orchestrator::launcher::DelegateOutcome::Rejected
        );
        let connection = rusqlite::Connection::open(&reservation_db).unwrap();
        let remaining: i64 = connection
            .query_row(
                "SELECT COUNT(*) FROM reservations WHERE env='sub' AND drone=?1",
                [&task_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            remaining, 0,
            "rejected query must release placement reservation"
        );
        let ack = session
            .inner
            .delegate(&task_id, &plan, &workspace)
            .await
            .unwrap();
        assert!(matches!(ack, noko_mesh::rpc::DelegateAck::Rejected(_)));
        stop_main.send(()).unwrap();
        main_task.await.unwrap().unwrap();
        stop_sub.send(()).unwrap();
        sub_task.await.unwrap().unwrap();
        return;
    }
    assert_eq!(
        delegator.query_attempt(drone_id, plan.attempt).await,
        noko_orchestrator::launcher::DelegateOutcome::Accepted
    );
    assert!(delegator.delegate(&plan, "sub").await.unwrap().accepted);
    assert_eq!(session.calls.load(std::sync::atomic::Ordering::SeqCst), 3);
    if reconnect {
        stop_main.send(()).unwrap();
        main_task.await.unwrap().unwrap();
        delegator.node_offline("sub", 0).unwrap();
        assert!(
            !delegator
                .node_grace_expired("sub", 900_000)
                .unwrap()
                .is_empty()
        );
        let restarted = build_node(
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
                "sub-peer".parse().unwrap(),
            )]))),
            adapter.clone(),
        )
        .unwrap()
        .with_main_lifecycle(adapter.clone());
        let restarted_epoch = restarted.epoch();
        let restarted_sessions = restarted.sessions();
        let (stop_restarted, restarted_stopped) = oneshot::channel::<()>();
        let restarted_task = tokio::spawn(restarted.run(async {
            let _ = restarted_stopped.await;
        }));
        let connected = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                if let Some(connection) = restarted_sessions.read().await.get("sub").cloned() {
                    break connection;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let phase = MainFenceStore::new(
                    noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
                )
                .unwrap()
                .get(&task_id)
                .unwrap()
                .phase;
                if phase == MainFencePhase::Cancelling("sub".into(), 1) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
        let reply = connected
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(noko_mesh::rpc::CancelParams {
                    task_id: task_id.clone(),
                    attempt_id: 1,
                    epoch: restarted_epoch,
                })
                .unwrap(),
            )
            .await
            .unwrap();
        assert!(matches!(
            serde_json::from_value::<noko_mesh::rpc::CancelResult>(reply).unwrap(),
            noko_mesh::rpc::CancelResult::CancelAck { .. }
        ));
        stop_restarted.send(()).unwrap();
        restarted_task.await.unwrap().unwrap();
        stop_sub.send(()).unwrap();
        sub_task.await.unwrap().unwrap();
        let mut fences = MainFenceStore::new(
            noko_mesh::db::open(&main_mesh_path, &noko_clock::SystemClock).unwrap(),
        )
        .unwrap();
        let state = fences
            .transition(&task_id, MainFenceEvent::AckCancelled("sub".into(), 1))
            .unwrap();
        assert_eq!(state.phase, MainFencePhase::Unplaced);
        redispatch::run(
            main_dir.path(),
            &fixture,
            adapter.clone(),
            delegator.clone(),
            plan.clone(),
            task_id.clone(),
        )
        .await;
        return;
    }
    let reservation_connection = rusqlite::Connection::open(&reservation_db).unwrap();
    if fail_release {
        reservation_connection
            .execute_batch("DROP TABLE reservations")
            .unwrap();
    }
    release.notify_one();
    if pause_commit {
        tokio::time::timeout(Duration::from_secs(10), entered.notified())
            .await
            .unwrap();
        let retained: u64 = adapter
            .result_artifacts
            .lock()
            .unwrap()
            .staged_lengths()
            .iter()
            .sum();
        assert!(retained > 0);
        assert!(
            adapter
                .result_artifacts
                .lock()
                .unwrap()
                .set_max_artifact_bytes(retained - 1)
                .is_err()
        );
        finish_second_result_during_pause(&adapter, &main_mesh_path, &resume).await;
    }
    let expected = ArtifactBinding {
        digest,
        peer: "main".into(),
        epoch,
        topic: binding.topic,
        task: binding.task,
        attempt: 1,
    };
    assert!(cache.published_binding_matches(&expected));
    let mut saw_progress = false;
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let (signal_drone, _, signal) = signal_rx.recv().await.unwrap();
            if signal_drone != drone_id {
                continue;
            }
            match signal {
                noko_orchestrator::launcher::DroneSignal::Progress { seq: 1, .. } => {
                    saw_progress = true
                }
                noko_orchestrator::launcher::DroneSignal::Event(
                    noko_orchestrator::state::DroneEvent::CompleteOk,
                ) => break,
                _ => {}
            }
        }
    })
    .await
    .unwrap();
    assert!(
        saw_progress,
        "launcher progress must reach MainDelegateAdapter"
    );
    if fail_release {
        let mut staging = adapter.result_artifacts.lock().unwrap();
        let lengths = staging.staged_lengths();
        assert_eq!(lengths.len(), 2, "output and patch must both remain staged");
        assert!(lengths.iter().all(|length| *length > 0));
        staging
            .set_max_artifact_bytes(lengths.iter().sum())
            .unwrap();
        drop(staging);
        reservation_connection.execute_batch("BEGIN IMMEDIATE; CREATE TABLE reservations (env TEXT NOT NULL, drone TEXT NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(env, drone));").unwrap();
        assert_eq!(reservation_connection.execute("INSERT INTO reservations (env, drone, expires_at) VALUES ('sub', ?1, 9223372036854775807)", [&task_id]).unwrap(), 1);
        reservation_connection.execute_batch("COMMIT").unwrap();
    }
    {
        let plans = scripted.plans.lock().unwrap();
        assert_eq!(
            plans[0].payloads[&noko_workflow::model::NodeId::new("agent").unwrap()],
            json!({"prompt":"hello"})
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
    if fail_release {
        assert_eq!(
            *acknowledgements.lock().unwrap(),
            vec![noko_mesh::rpc::ResultAck::Duplicate]
        );
        assert_eq!(
            reservation_connection
                .query_row(
                    "SELECT COUNT(*) FROM reservations WHERE env='sub' AND drone=?1",
                    [&task_id],
                    |row| row.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
        let mut staging = adapter.result_artifacts.lock().unwrap();
        assert!(staging.is_empty());
        staging.set_max_artifact_bytes(0).unwrap();
        drop(staging);
        while let Ok((_, _, signal)) = signal_rx.try_recv() {
            assert!(!matches!(
                signal,
                noko_orchestrator::launcher::DroneSignal::Event(_)
            ));
        }
    } else {
        assert_eq!(
            *acknowledgements.lock().unwrap(),
            vec![
                noko_mesh::rpc::ResultAck::Committed,
                noko_mesh::rpc::ResultAck::Duplicate
            ]
        );
    }
    let output_db = noko_orchestrator::db::open(&main_output_db, &noko_clock::SystemClock).unwrap();
    let count: i64 = output_db
        .connection()
        .query_row("SELECT COUNT(*) FROM outputs", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, if pause_commit { 2 } else { 1 });
    let sub_workspace = fixture
        .app
        .join("mesh/workspaces")
        .join(drone_id.to_string())
        .join("1");
    assert_eq!(
        git(
            &fixture.repo,
            &["rev-parse", &format!("refs/noko/drones/{drone_id}")]
        ),
        git(&sub_workspace, &["rev-parse", "HEAD"])
    );
    stop_main.send(()).unwrap();
    main_task.await.unwrap().unwrap();
    stop_sub.send(()).unwrap();
    sub_task.await.unwrap().unwrap();
}

struct LoseDelegateAcks {
    inner: noko_mesh::node::MeshMainSession,
    calls: std::sync::atomic::AtomicUsize,
    drop_request: bool,
}
impl noko_mesh::delegate_main::MainSession for LoseDelegateAcks {
    fn query_attempt<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::QueryAttemptResult>>
    {
        self.inner.query_attempt(task, attempt)
    }
    fn delegate<'a>(
        &'a self,
        task: &'a str,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        workspace: &'a noko_mesh::delegate_main::WorkspaceArtifacts,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::DelegateAck>> {
        Box::pin(async move {
            if self.drop_request {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                return Err(std::io::Error::other("simulated lost delegation request"));
            }
            let ack = self.inner.delegate(task, plan, workspace).await?;
            let call = self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if call < 3 {
                Err(std::io::Error::other(
                    "simulated lost delegation acknowledgement",
                ))
            } else {
                Ok(ack)
            }
        })
    }
}

struct WorkspaceBuilder(noko_mesh::bundle::WorkflowBundle);
impl noko_mesh::node::DelegateRequestBuilder for WorkspaceBuilder {
    fn build(
        &self,
        task: &str,
        plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
        workspace: &noko_mesh::delegate_main::WorkspaceArtifacts,
        epoch: u64,
    ) -> std::io::Result<(
        noko_mesh::bundle::WorkflowBundle,
        noko_mesh::rpc::DelegateParams,
    )> {
        Ok((
            self.0.clone(),
            noko_mesh::rpc::DelegateParams {
                task_id: task.into(),
                attempt_id: u64::from(plan.attempt),
                hop_count: 0,
                topic_id: plan.topic.to_string(),
                workflow_sha256: self.0.digest()?,
                params: json!({}),
                required_tags: vec![],
                required_capabilities: vec![],
                required_vendors: vec![],
                policy: noko_mesh::rpc::TopicSandboxCeiling {
                    allowed_executables: None,
                    denied_executables: vec![],
                    max_tier: None,
                },
                workspace: workspace.spec.clone(),
                wait_user_timeout_s: 1,
                deadline_ms: 10000,
                epoch,
            },
        ))
    }
}

struct CommittingLauncher(
    Arc<noko_orchestrator::launcher::testing::ScriptedLauncher>,
    Arc<tokio::sync::Notify>,
);
impl noko_orchestrator::launcher::DroneLauncher for CommittingLauncher {
    fn launch<'a>(
        &'a self,
        plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        cancellation: tokio_util::sync::CancellationToken,
    ) -> noko_mesh::identity::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            tokio::select! {
                () = self.1.notified() => {},
                () = cancellation.cancelled() => return Err(noko_orchestrator::launcher::LaunchError("cancelled".into())),
            }
            let noko_orchestrator::caps::WorkspaceSnapshot::Local { root } = &plan.workspace else {
                panic!("expected local workspace")
            };
            assert_eq!(
                std::fs::read_to_string(root.join("tracked")).unwrap(),
                "dirty change\n"
            );
            std::fs::write(root.join("tracked"), "drone change\n").unwrap();
            git(root, &["add", "tracked"]);
            git(
                root,
                &[
                    "-c",
                    "user.name=Test",
                    "-c",
                    "user.email=test@example.invalid",
                    "commit",
                    "-m",
                    "drone",
                ],
            );
            self.0.launch(plan, sink, cancellation).await
        })
    }
    fn answer<'a>(
        &'a self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
        request_id: noko_orchestrator::ids::EscalationRequestId,
        answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_mesh::identity::BoxFuture<'a, Result<(), noko_orchestrator::launcher::LaunchError>>
    {
        self.0.answer(drone, attempt, request_id, answer)
    }
}

struct GitWorkspace {
    _temp: tempfile::TempDir,
    root: std::path::PathBuf,
    repo: std::path::PathBuf,
    app: std::path::PathBuf,
    base: String,
}
impl GitWorkspace {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let root = temp.path().canonicalize().unwrap();
        let repo = root.join("repo");
        let app = root.join("app");
        for name in ["repo", "app", "owner", "state", "stage", "artifacts"] {
            std::fs::create_dir(root.join(name)).unwrap();
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(
                root.join("artifacts"),
                std::fs::Permissions::from_mode(0o700),
            )
            .unwrap();
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.join("stage"), std::fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        git(&repo, &["init"]);
        std::fs::write(repo.join("tracked"), "base\n").unwrap();
        git(&repo, &["add", "tracked"]);
        git(
            &repo,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                "base",
            ],
        );
        let base = git(&repo, &["rev-parse", "HEAD"]).trim().to_owned();
        std::fs::write(repo.join("tracked"), "dirty change\n").unwrap();
        Self {
            _temp: temp,
            root,
            repo,
            app,
            base,
        }
    }
    fn exporter(&self) -> noko_mesh::sync::BundleExporter {
        use noko_sandbox::{
            HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
        };
        #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
        let mut exporter = noko_mesh::sync::BundleExporter {
            git: "/usr/bin/git".into(),
            repository: self.repo.clone(),
            staging: self.root.join("stage"),
            policy: SandboxPolicy {
                backend: SandboxBackend::Auto,
                ipc: SandboxIpcProfile::GeneralCommand,
                network: NetworkPolicy::Denied,
                working_dir: self.repo.clone(),
                read_paths: vec![self.repo.clone()],
                write_paths: vec![self.root.join("stage")],
                deny_write_paths: vec![],
                credential_paths: vec![],
                environment: Default::default(),
            },
            host: HostPaths {
                app_root: self.app.clone(),
                owner_home: self.root.join("owner"),
                state_dir: self.root.join("state"),
            },
            deny_globs: vec![],
            max_workspace_bytes: 256 * 1024 * 1024,
        };
        #[cfg(target_os = "macos")]
        {
            let output = std::process::Command::new("/usr/bin/xcrun")
                .args(["--find", "git"])
                .output()
                .unwrap();
            assert!(output.status.success());
            exporter.git = String::from_utf8(output.stdout).unwrap().trim().into();
            let developer = exporter
                .git
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap();
            exporter.policy.read_paths.push(developer.to_path_buf());
        }
        exporter
    }
    fn importer(&self) -> noko_mesh::sync::BundleImporter {
        let export = self.exporter();
        noko_mesh::sync::BundleImporter {
            git: export.git,
            app_root: self.app.clone(),
            artifact_dir: self.root.join("artifacts"),
            checkout: None,
            sccache_dir: None,
            policy: export.policy,
            host: export.host,
        }
    }
    fn plan(
        &self,
        drone_id: noko_orchestrator::ids::DroneId,
    ) -> noko_orchestrator::caps::ResolvedLaunchPlan {
        use noko_orchestrator::caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        };
        ResolvedLaunchPlan {
            payloads: Default::default(),
            drone_id,
            attempt: 1_u64.try_into().unwrap(),
            topic: "topic:test".parse().unwrap(),
            origin: WorkflowOrigin::Registered,
            definition: json!({}),
            definition_sha256: "0".repeat(64),
            params: json!({}),
            caps: WorkflowCaps::default(),
            static_valid: true,
            policy_satisfied: true,
            effective_policy: Default::default(),
            workspace: WorkspaceSnapshot::Worktree {
                path: self.repo.clone(),
                branch: "fixture".into(),
                base_commit: self.base.clone(),
            },
            executor: Executor::Local,
            previous_outputs: vec![],
            digest: LaunchDigest("0".repeat(64)),
        }
    }
}
fn git(repo: &std::path::Path, args: &[&str]) -> String {
    let output = std::process::Command::new("/usr/bin/git")
        .current_dir(repo)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .args(["-c", "core.hooksPath=/dev/null"])
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

#[path = "redispatch.rs"]
mod redispatch;
