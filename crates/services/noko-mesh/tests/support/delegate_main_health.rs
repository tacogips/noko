#[tokio::test]
async fn node_lost_marks_disconnected_and_reconnect_resumes() {
    use noko_orchestrator::{
        launcher::{DroneSignal, RemoteDroneExecutor},
        state::{DroneEvent, EscalationKind},
    };
    let dir = tempfile::tempdir().unwrap();
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    let task = format!("main/{}", plan.drone_id);
    store(&dir)
        .transition(&task, MainFenceEvent::AckAccepted("peer".into(), 1))
        .unwrap();
    let signals = main.node_offline("peer", 10).unwrap();
    assert!(
        signals.iter().any(|(d, _, s)| *d == plan.drone_id
            && matches!(s, DroneSignal::Event(DroneEvent::NodeLost)))
    );
    assert!(signals.iter().any(|(d, _, s)| *d == plan.drone_id && matches!(s, DroneSignal::Escalation { kind: EscalationKind::NodeDisconnected { node }, .. } if node == "peer")));
    assert!(main.node_grace_expired("peer", 899_999).unwrap().is_empty());
    let tasks = [noko_mesh::rpc::ActiveTask {
        task_id: task.clone(),
        attempt_id: 1,
        state: "running".into(),
    }];
    let signals = main.node_reconnected("peer", &tasks).unwrap();
    assert!(signals.iter().any(|(d, _, s)| *d == plan.drone_id
        && matches!(s, DroneSignal::Event(DroneEvent::NodeReconnected))));
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::Active("peer".into(), 1)
    );
}

#[tokio::test]
async fn reconnect_after_grace_cancels_terminated_attempt() {
    use noko_orchestrator::{
        launcher::{DroneSignal, RemoteDroneExecutor},
        state::DroneEvent,
    };
    let dir = tempfile::tempdir().unwrap();
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    let task = format!("main/{}", plan.drone_id);
    store(&dir)
        .transition(&task, MainFenceEvent::AckAccepted("peer".into(), 1))
        .unwrap();
    main.node_offline("peer", 10).unwrap();
    drop(main);
    let scheduler = noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap()).unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(), store(&dir), std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    assert!(main.node_offline("peer", 100).unwrap().is_empty());
    assert!(
        main.node_grace_expired("peer", 900_010)
            .unwrap()
            .iter()
            .any(|(_, _, s)| matches!(s, DroneSignal::Event(DroneEvent::FailError)))
    );
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::Active("peer".into(), 1)
    );
    drop(main);
    let scheduler = noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap()).unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(), store(&dir), std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    assert!(main.node_grace_expired("peer", 1_000_000).unwrap().is_empty());
    let tasks = [noko_mesh::rpc::ActiveTask {
        task_id: task.clone(),
        attempt_id: 1,
        state: "running".into(),
    }];
    let signals = main.node_reconnected("peer", &tasks).unwrap();
    assert!(
        !signals
            .iter()
            .any(|(_, _, s)| matches!(s, DroneSignal::Event(DroneEvent::NodeReconnected)))
    );
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::Cancelling("peer".into(), 1)
    );
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let queue = noko_mesh::outbox::Outbox::with_defaults(
        db::open(&path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert!(
        queue
            .due("peer", i64::MAX, 10)
            .unwrap()
            .iter()
            .any(|e| e.key.task_id == task
                && e.key.attempt_id == "1"
                && e.key.op == noko_mesh::outbox::OutboxOp::DroneCancel)
    );
}

#[tokio::test]
async fn reconcile_cancels_orphaned_remote_attempt() {
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    let task = format!("main/{}", plan.drone_id);
    store(&dir)
        .transition(&task, MainFenceEvent::Complete("peer".into(), 1))
        .unwrap();
    let tasks = [noko_mesh::rpc::ActiveTask {
        task_id: task.clone(),
        attempt_id: 1,
        state: "running".into(),
    }];
    main.node_reconnected("peer", &tasks).unwrap();
    let queue = noko_mesh::outbox::Outbox::with_defaults(
        db::open(&path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let due = queue.due("peer", i64::MAX, 10).unwrap();
    assert!(due.iter().any(|e| e.key.task_id == task
        && e.key.attempt_id == "1"
        && e.key.op == noko_mesh::outbox::OutboxOp::DroneCancel));
}


#[tokio::test]
async fn escalation_for_inactive_attempt_rejected() {
    use noko_mesh::{
        delegate_main::InboundSession,
        framing::StreamClass,
        ingress::{ConnPhase, MeshIngress, PeerBinding},
        rpc::{EscalateParams, NodeRole, WireMethod},
    };
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    let clock = std::sync::Arc::new(noko_clock::SystemClock);
    let drone_store = noko_orchestrator::state::DroneStore::new(
        noko_orchestrator::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap(),
        clock,
        noko_redact::Redactor::new(),
    );
    let ingress = MeshIngress {
        peer_authenticated: true,
        session_ready: true,
        negotiated_v2: true,
        sender_role: NodeRole::Sub,
        receiver_role: NodeRole::Main,
        method: WireMethod::DroneEscalate,
        stream_class: StreamClass::Task,
        hop_count: 0,
        msg_epoch: 1,
        known_epoch: 1,
    };
    let phase = ConnPhase::Ready {
        version: 2,
        peer_env: "peer".into(),
        peer_bot: "bot".into(),
        peer_epoch: 1,
    };
    let binding = PeerBinding {
        env_id: "peer".into(),
        active_bot: Some("bot".into()),
        known_epoch: 1,
    };
    let session = InboundSession {
        ingress: &ingress,
        phase: &phase,
        binding: &binding,
    };
    let task = format!("main/{}", plan.drone_id);
    let mut msg = EscalateParams {
        task_id: task.clone(),
        attempt_id: 1,
        request_id: "request".into(),
        kind: serde_json::json!({"Question": {"text": "test"}}),
        epoch: 1,
    };
    assert!(
        main.inbound_escalation(&session, &msg, &drone_store)
            .is_err()
    );
    let mut fence = store(&dir);
    fence
        .transition(&task, MainFenceEvent::AckAccepted("peer".into(), 1))
        .unwrap();
    msg.attempt_id = 2;
    assert!(
        main.inbound_escalation(&session, &msg, &drone_store)
            .is_err()
    );
    fence
        .transition(&task, MainFenceEvent::Complete("peer".into(), 1))
        .unwrap();
    msg.attempt_id = 1;
    assert!(
        main.inbound_escalation(&session, &msg, &drone_store)
            .is_err()
    );
    for id in [1_u64, 2] {
        assert!(
            drone_store
                .get_escalation(
                    plan.drone_id,
                    id.try_into().unwrap(),
                    &"request".parse().unwrap()
                )
                .unwrap()
                .is_none()
        );
    }
}

