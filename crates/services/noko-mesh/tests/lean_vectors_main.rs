use noko_mesh::{
    db,
    delegate_main::{MainFenceEvent, MainFencePhase, MainFenceStore},
};

#[test]
fn lean_md_vectors_main_fence() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let mut store =
        MainFenceStore::new(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap();
    let task = "vector";

    // Start the vector at attempt 5 by completing four rejected dispatches.
    for attempt in 1..5 {
        store
            .transition(task, MainFenceEvent::DispatchTo("seed".into()))
            .unwrap();
        store
            .transition(task, MainFenceEvent::AckRejected("seed".into(), attempt))
            .unwrap();
    }
    // vector_md_08: dispatch assigns the current attempt and advances the counter.
    let pending = store
        .transition(task, MainFenceEvent::DispatchTo("9".into()))
        .unwrap();
    assert_eq!(pending.next_attempt_id, 6);
    assert_eq!(pending.phase, MainFencePhase::PendingAck("9".into(), 5));
    // vector_md_09 and vector_md_10: timeout and spillover do not change it.
    assert_eq!(
        store.transition(task, MainFenceEvent::AckTimeout).unwrap(),
        pending
    );
    assert_eq!(
        store
            .transition(task, MainFenceEvent::DispatchTo("10".into()))
            .unwrap(),
        pending
    );
    // vector_md_11: rejection frees the fence and the next dispatch is fresh.
    let released = store
        .transition(task, MainFenceEvent::AckRejected("9".into(), 5))
        .unwrap();
    assert_eq!(released.next_attempt_id, 6);
    assert_eq!(released.phase, MainFencePhase::Unplaced);
    let next = store
        .transition(task, MainFenceEvent::DispatchTo("10".into()))
        .unwrap();
    assert_eq!(next.next_attempt_id, 7);
    assert_eq!(next.phase, MainFencePhase::PendingAck("10".into(), 6));
    // vector_md_12: old acknowledgements cannot activate the new attempt.
    assert_eq!(
        store
            .transition(task, MainFenceEvent::AckAccepted("9".into(), 5))
            .unwrap(),
        next
    );
}

#[test]
fn lean_vector_names_exist_main() {
    let lean = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for number in (8..=12).chain(25..=27) {
        assert!(lean.contains(&format!("theorem vector_md_{number:02} ")));
    }
    for name in ["stepMainFence", "acceptResult"] {
        assert!(lean.contains(&format!("def {name} ")));
    }
}
