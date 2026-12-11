//! Executable counterparts of the named Lean handshake and mux vectors.

#[test]
fn lean_vector_names_exist_handshake() {
    let source = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for name in [
        "vector_tm_01",
        "vector_tm_02",
        "vector_tm_03",
        "vector_tm_04",
        "vector_tm_05",
        "vector_md_14",
    ] {
        assert!(
            source.contains(&format!("theorem {name} ")),
            "missing Lean vector {name}"
        );
    }
}

#[test]
fn lean_tm_vectors_handshake() {
    use noko_mesh::handshake::{HandshakeError, HandshakeStore, start_node_epoch};
    use noko_mesh::ids::TailcatPeerId;
    use noko_mesh::ingress::ConnPhase;
    use noko_mesh::rpc::{HelloParams, NodeRole};

    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let _guard = start_node_epoch(dir.path()).unwrap();
    let store = HandshakeStore::open(dir.path(), NodeRole::Main, "local-env").unwrap();
    let peer: TailcatPeerId = "node-peer".parse().unwrap();
    let wrong_peer: TailcatPeerId = "node-other".parse().unwrap();
    store.enroll_peer("peer-env", &peer, NodeRole::Sub).unwrap();
    let mut params = HelloParams {
        protocol_versions: vec![2],
        env_id: "peer-env".into(),
        bot_id: "bot-a".into(),
        epoch: 4,
        role: NodeRole::Sub,
    };
    store
        .handle_hello(&ConnPhase::Unauthenticated, &peer, &params)
        .unwrap();
    // vector_tm_01: authenticated transport identity differs from enrolled peer.
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &wrong_peer, &params),
        Err(HandshakeError::AuthRequired)
    ));
    // vector_tm_02: epoch rollback.
    params.epoch = 3;
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer, &params),
        Err(HandshakeError::StaleEpoch)
    ));
    // vector_tm_03: a competing bot at the same epoch.
    params.epoch = 4;
    params.bot_id = "bot-b".into();
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer, &params),
        Err(HandshakeError::ConflictingBotAtEpoch)
    ));
    // vector_tm_04: a newer epoch installs the new bot.
    params.epoch = 5;
    let (phase, _) = store
        .handle_hello(&ConnPhase::Unauthenticated, &peer, &params)
        .unwrap();
    assert!(matches!(phase, ConnPhase::Ready { peer_epoch: 5, .. }));
    assert_eq!(
        store
            .binding("peer-env")
            .unwrap()
            .unwrap()
            .active_bot
            .as_deref(),
        Some("bot-b")
    );
    // vector_tm_05: the offered and hosted versions do not intersect.
    params.protocol_versions = vec![1];
    params.epoch = 6;
    assert!(matches!(
        store.handle_hello(&ConnPhase::Unauthenticated, &peer, &params),
        Err(HandshakeError::UnsupportedVersion)
    ));
}

#[tokio::test]
async fn lean_md_vectors_mux_priority() {
    use noko_mesh::framing::MeshLimits;
    use noko_mesh::transport::PriorityGate;
    use std::time::Duration;

    let gate = PriorityGate::new(&MeshLimits::default());
    // Hold the writer while four data chunks queue ahead of the control frame.
    let initial_control = gate.control().await.unwrap();
    let (order_tx, mut order_rx) = tokio::sync::mpsc::unbounded_channel();
    let (started_tx, mut started_rx) = tokio::sync::mpsc::unbounded_channel();
    let mut data_tasks = Vec::new();
    for index in 0..4 {
        let data_gate = gate.clone();
        let order_tx = order_tx.clone();
        let started_tx = started_tx.clone();
        data_tasks.push(tokio::spawn(async move {
            started_tx.send(()).unwrap();
            let _permit = data_gate.data().await.unwrap();
            order_tx.send(Some(index)).unwrap();
        }));
    }
    for _ in 0..4 {
        started_rx.recv().await.unwrap();
    }
    let control_gate = gate.clone();
    let control = tokio::spawn(async move {
        started_tx.send(()).unwrap();
        let _permit = control_gate.control().await.unwrap();
        order_tx.send(None).unwrap();
    });
    started_rx.recv().await.unwrap();
    drop(initial_control);
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(1), order_rx.recv())
            .await
            .unwrap(),
        Some(None),
        "queued control must precede all four data chunks"
    );
    control.await.unwrap();
    for task in data_tasks {
        tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .unwrap()
            .unwrap();
    }
    let mut seen = Vec::new();
    while let Ok(Some(index)) = order_rx.try_recv() {
        seen.push(index);
    }
    seen.sort_unstable();
    assert_eq!(seen, [0, 1, 2, 3]);
}
