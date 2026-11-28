use noko_session::{BackendSessionId, SessionId, SessionStatus};

#[test]
fn identifiers_are_validated_on_construction_and_deserialization() {
    for invalid in ["", "-start", ".start", "a..b", "a/b", &"a".repeat(129)] {
        assert!(SessionId::new(invalid).is_err(), "{invalid:?}");
        assert!(serde_json::from_value::<SessionId>(serde_json::json!(invalid)).is_err());
    }
    assert!(SessionId::new("a".repeat(128)).is_ok());
    assert!(BackendSessionId::new(" ").is_err());
    assert!(BackendSessionId::new("x\ny").is_err());
    assert!(BackendSessionId::new("backend-1").is_ok());
}

#[test]
fn terminal_statuses_are_explicit() {
    for status in [
        SessionStatus::Completed,
        SessionStatus::Failed,
        SessionStatus::Cancelled,
    ] {
        assert!(status.is_terminal());
    }
    for status in [
        SessionStatus::Created,
        SessionStatus::Running,
        SessionStatus::Suspended,
    ] {
        assert!(!status.is_terminal());
    }
}

#[test]
fn memory_store_round_trips_snapshots() {
    use chrono::Utc;
    use noko_session::{MemStore, SessionSnapshot, SessionStore, SnapshotLoader, StoreError};
    use noko_workflow::model::WorkflowId;
    let id = SessionId::new("s1").unwrap();
    let now = Utc::now();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    let store = MemStore::new();
    assert!(matches!(store.load(&id), Err(StoreError::NotFound)));
    store.save(&snapshot).unwrap();
    assert_eq!(store.load_snapshot(&id).unwrap(), snapshot);
}

#[test]
fn nested_reservation_is_idempotent_and_rejects_divergence() {
    use noko_session::{
        ExecutionId, InvocationKey, MemStore, NestedInvocationKind, NestedInvocationPhase,
        NestedInvocationStore, NestedReservation, StoreError,
    };
    let parent = SessionId::new("parent").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    let key = InvocationKey::derive(&parent, &execution, "branch");
    let reservation = NestedReservation {
        key: key.clone(),
        parent_session_id: parent,
        source_step_execution_id: execution,
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: serde_json::json!({}),
    };
    let store = MemStore::new();
    assert_eq!(
        store.reserve(&reservation).unwrap().phase,
        NestedInvocationPhase::Prepared
    );
    assert_eq!(
        store.reserve(&reservation).unwrap(),
        NestedInvocationStore::load(&store, &key).unwrap().unwrap()
    );
    let mut divergent = reservation;
    divergent.child_session_id = SessionId::new("other").unwrap();
    assert!(matches!(
        store.reserve(&divergent),
        Err(StoreError::InvocationConflict)
    ));
}
