use noko_mesh::outbox::{EnqueueOutcome, Entry, Outbox, OutboxKey, OutboxOp};

fn entry(task: &str, attempts: u32, max_attempts: u32) -> Entry {
    Entry {
        key: OutboxKey {
            target_env: "1".into(),
            task_id: task.into(),
            attempt_id: "2".into(),
            op: OutboxOp::DroneCancel,
            request_id: String::new(),
        },
        payload_json: "{}".into(),
        attempts,
        max_attempts,
        next_attempt_at: 0,
        created_at: 0,
    }
}

#[test]
fn lean_md_vectors_v2_outbox() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let db = noko_mesh::db::open(&path, &noko_clock::SystemClock).unwrap();
    let mut queue = Outbox::new(db, 2).unwrap();
    let first = entry("1", 0, 3);
    let exhausted = entry("2", 3, 3);
    let third = entry("3", 0, 3);

    // enqueueV2 tests duplicate before capacity, including vector_tm_10.
    assert_eq!(queue.enqueue(&first).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(queue.enqueue(&first).unwrap(), EnqueueOutcome::Duplicate);
    assert_eq!(queue.enqueue(&exhausted).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(queue.enqueue(&first).unwrap(), EnqueueOutcome::Duplicate);
    assert_eq!(queue.enqueue(&third).unwrap(), EnqueueOutcome::Full);
    // pruneV2 partitions at attempts >= maxAttempts, then ackV2 reclaims a key.
    assert_eq!(queue.prune_dead_letters().unwrap(), vec![exhausted]);
    assert_eq!(queue.due("1", 0, 10).unwrap(), vec![first.clone()]);
    assert!(queue.ack(&first.key).unwrap());
    assert!(queue.due("1", 0, 10).unwrap().is_empty());
    assert_eq!(queue.enqueue(&first).unwrap(), EnqueueOutcome::Enqueued);
}

#[test]
fn lean_vector_names_exist_mesh_outbox() {
    let source = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for name in [
        "v2_outbox_capacity_invariant",
        "v2_outbox_rejects_duplicate",
        "v2_ack_reclaims_key",
        "vector_tm_06",
        "vector_tm_07",
        "vector_tm_10",
    ] {
        assert!(
            source.contains(&format!("theorem {name} ")),
            "missing Lean theorem {name}"
        );
    }
    for name in ["enqueueV2", "ackV2", "pruneV2"] {
        assert!(
            source.contains(&format!("def {name} ")),
            "missing Lean definition {name}"
        );
    }
}

#[test]
fn lean_tm_vectors_heartbeat() {
    use noko_mesh::heartbeat::{HeartbeatState, PeerHealth, Thresholds};

    // vector_tm_06 starts with online 0 and pending sequence 1.
    let mut state = HeartbeatState {
        health: PeerHealth::Online { missed: 0 },
        pending_seq: Some(1),
        ..HeartbeatState::default()
    };
    let thresholds = Thresholds::new(2, 4).unwrap();
    for expected in [
        PeerHealth::Online { missed: 1 },
        PeerHealth::Suspected { missed: 2 },
        PeerHealth::Suspected { missed: 3 },
        PeerHealth::Offline,
    ] {
        state.on_miss(thresholds);
        assert_eq!(state.health, expected);
    }
    // vector_tm_07: an otherwise valid acknowledgment cannot resurrect offline.
    state.pending_seq = Some(1);
    state.on_ack(true, 1);
    assert_eq!(state.health, PeerHealth::Offline);
}
