use super::*;
use noko_sqlitex::turso::params;

#[test]
fn workflow_context_history_requires_immutable_owner_and_origin() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let pinned = |origin| json!({"version":3,"workflowSource":{"originId":origin,"mutableRegistryDigest":"tree","definitionRevision":"revision"}});
    for (id, owner, admission) in [
        ("same", "owner", pinned("origin")),
        ("foreign", "owner", pinned("other")),
        ("other-owner", "other", pinned("origin")),
        ("unpinned", "owner", json!({"version":2})),
    ] {
        store
            .create_owned_snapshot_with_admission(&snapshot(id), owner, "workflow", &admission)
            .unwrap();
    }
    let mut forged = snapshot("forged");
    forged.metadata = pinned("origin");
    store
        .create_owned_snapshot(&forged, "owner", "workflow")
        .unwrap();
    let mut running = snapshot("running");
    running.status = SessionStatus::Running;
    store
        .create_owned_snapshot_with_admission(&running, "owner", "workflow", &pinned("origin"))
        .unwrap();
    let workflow = WorkflowId::new("workflow").unwrap();
    let current = SessionId::new("current").unwrap();
    drop(store);
    let store = open(&root);
    let found = store
        .recent_workflow_context_history("owner", &workflow, "origin", &current, 100)
        .unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].session_id.as_str(), "same");
    assert!(
        store
            .recent_workflow_context_history("owner", &workflow, "origin", &current, 101)
            .is_err()
    );
    assert!(
        store
            .recent_workflow_context_history(
                "owner",
                &workflow,
                "origin",
                &found[0].session_id,
                100
            )
            .unwrap()
            .is_empty()
    );
}

#[test]
fn legacy_nonterminal_rerun_is_rejected_after_reopen() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let mut source = snapshot("source");
    source.status = SessionStatus::Running;
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .unwrap();
    let request = commit(&source);
    drop(store);
    let reopened = open(&root);
    assert!(matches!(
        reopened.commit_rerun(&request),
        Err(StoreError::InvocationConflict)
    ));
    missing(&reopened, &request.destination.session_id);
}

#[test]
fn timeout_and_ambiguous_admissions_cannot_rerun_after_reopen() {
    for admission in [
        json!({}),
        json!({"version": 2, "defaultTimeoutMs": 5}),
        json!({"version": 2}),
        json!({"version": 2, "defaultTimeoutMs": "invalid"}),
        json!({"version": 3}),
    ] {
        let root = tempfile::tempdir().unwrap();
        let store = open(&root);
        let source = snapshot("source");
        store
            .create_owned_snapshot_with_admission(&source, "owner", "workflow", &admission)
            .unwrap();
        let request = commit(&source);
        drop(store);
        let reopened = open(&root);
        assert!(matches!(
            reopened.commit_rerun_with_admission(&request, Some(&admission)),
            Err(StoreError::InvocationConflict)
        ));
        missing(&reopened, &request.destination.session_id);
    }
}

#[test]
fn mutable_snapshots_cannot_replace_or_create_admission() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let mut source = snapshot("source");
    let admitted = json!({"mode": "trusted-default"});
    store
        .create_owned_snapshot_with_admission(&source, "owner", "workflow", &admitted)
        .unwrap();

    source.metadata = json!({"admission": {"mode": "changed"}, "other": 5});
    store.save(&source).unwrap();
    assert!(
        store
            .load_owned_snapshot_with_admission(&source.session_id, "other")
            .unwrap()
            .is_none()
    );
    let owned = store
        .load_owned_snapshot_with_admission(&source.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(owned.workflow_name, "workflow");
    assert_eq!(owned.snapshot, source);
    assert_eq!(owned.admission, Some(admitted));

    let mut legacy = snapshot("legacy");
    store
        .create_owned_snapshot(&legacy, "owner", "workflow")
        .unwrap();
    legacy.metadata = source.metadata.clone();
    store.save(&legacy).unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&legacy.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.snapshot, legacy);
    assert!(loaded.admission.is_none());
    assert!(matches!(
        store.create_owned_snapshot_with_admission(
            &legacy,
            "owner",
            "workflow",
            &json!({"mode": "late"})
        ),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn rerun_rechecks_and_copies_source_admission() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let source = snapshot("source");
    let admitted = json!({"version": 1, "selector": {"profile": "host"}, "limit": 2});
    store
        .create_owned_snapshot_with_admission(&source, "owner", "workflow", &admitted)
        .unwrap();
    let mut request = commit(&source);
    request.destination.metadata = json!({"admission": {"selector": "forged"}});
    for wrong in [None, Some(&json!({"selector": "other"}))] {
        assert!(matches!(
            store.commit_rerun_with_admission(&request, wrong),
            Err(StoreError::InvocationConflict)
        ));
        missing(&store, &request.destination.session_id);
    }
    store
        .commit_rerun_with_admission(&request, Some(&admitted))
        .unwrap();
    drop(store);

    let store = open(&root);
    let loaded = store
        .load_owned_snapshot_with_admission(&request.destination.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.snapshot, request.destination);
    assert_eq!(loaded.admission, Some(admitted));
    assert!(
        store
            .load_owned_snapshot_with_admission(&request.destination.session_id, "other")
            .unwrap()
            .is_none()
    );
}

#[test]
fn admission_insert_failure_rolls_back_owned_snapshot_and_delete_retires_admission() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let source = snapshot("source");
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch(
                    "CREATE TEMP TRIGGER reject_fixture BEFORE INSERT ON workflow_execution_admissions
                     BEGIN SELECT RAISE(ABORT, 'fixture insertion failed'); END;",
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    assert!(
        store
            .create_owned_snapshot_with_admission(&source, "owner", "workflow", &json!({}))
            .is_err()
    );
    missing(&store, &source.session_id);
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch("DROP TRIGGER reject_fixture")
                .unwrap();
            Ok(())
        })
        .unwrap();
    store
        .create_owned_snapshot_with_admission(&source, "owner", "workflow", &json!({}))
        .unwrap();
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "DELETE FROM workflow_runtime_snapshots WHERE session_id=?1",
                    params![source.session_id.as_str()],
                )
                .unwrap();
            let count: i64 = tx
                .connection()
                .query_row(
                    "SELECT count(*) FROM workflow_execution_admissions WHERE session_id=?1",
                    params![source.session_id.as_str()],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(count, 0);
            Ok(())
        })
        .unwrap();
    missing(&store, &source.session_id);
}

#[test]
fn opening_current_generation_database_adds_admission_storage() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let source = snapshot("source");
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .unwrap();
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch(
                    "DROP TRIGGER workflow_execution_admission_delete;
                     DROP TABLE workflow_execution_admissions;",
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    drop(store);

    let store = open(&root);
    let loaded = store
        .load_owned_snapshot_with_admission(&source.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.snapshot, source);
    assert!(loaded.admission.is_none());
    let destination = snapshot("new");
    store
        .create_owned_snapshot_with_admission(&destination, "owner", "workflow", &json!({}))
        .unwrap();
}

fn nested_admission(containers: usize) -> serde_json::Value {
    use serde_json::{Map, Value};

    let mut value = Value::Null;
    for depth in 1..containers {
        value = if depth % 2 == 0 {
            Value::Object(Map::from_iter([("nested".to_owned(), value)]))
        } else {
            Value::Array(vec![value])
        };
    }
    Value::Object(Map::from_iter([("nested".to_owned(), value)]))
}

#[test]
fn admission_nesting_limit_matches_decoder_without_losing_wide_records() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let accepted = snapshot("accepted");
    let mut at_limit = nested_admission(127);
    at_limit["wide"] = json!(vec![0; 16_384]);
    store
        .create_owned_snapshot_with_admission(&accepted, "owner", "workflow", &at_limit)
        .unwrap();
    let owned = store
        .load_owned_snapshot_with_admission(&accepted.session_id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(owned.admission, Some(at_limit));

    let rejected = snapshot("rejected");
    for depth in [128, 140] {
        assert!(matches!(
            store.create_owned_snapshot_with_admission(
                &rejected,
                "owner",
                "workflow",
                &nested_admission(depth)
            ),
            Err(StoreError::InvalidHistory(_))
        ));
        missing(&store, &rejected.session_id);
    }
    store
        .create_owned_snapshot_with_admission(&rejected, "owner", "workflow", &json!({}))
        .unwrap();
}

#[test]
fn corrupt_admission_never_loads_or_copies_to_a_rerun() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    let source = snapshot("source");
    store
        .create_owned_snapshot_with_admission(&source, "owner", "workflow", &json!({}))
        .unwrap();
    // Simulate pre-fix or corrupt storage through the test's direct connection.
    let bytes = serde_json::to_vec(&nested_admission(128)).unwrap();
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE workflow_execution_admissions SET admission_json=?1 WHERE session_id=?2",
                    noko_sqlitex::turso::params![bytes, source.session_id.as_str()],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();

    assert!(
        store
            .load_owned_snapshot_with_admission(&source.session_id, "other")
            .unwrap()
            .is_none()
    );
    assert!(matches!(
        store.load_owned_snapshot_with_admission(&source.session_id, "owner"),
        Err(StoreError::InvalidHistory(_))
    ));
    assert_eq!(store.load(&source.session_id).unwrap(), source);

    let request = commit(&source);
    assert!(matches!(
        store.commit_rerun(&request),
        Err(StoreError::InvalidHistory(_))
    ));
    assert!(matches!(
        store.commit_rerun_with_admission(&request, Some(&json!({}))),
        Err(StoreError::InvalidHistory(_))
    ));
    missing(&store, &request.destination.session_id);
}

#[test]
fn unresolved_attempt_blocks_atomic_rerun_after_reopen() {
    let root = tempfile::tempdir().unwrap();
    let (store, source, request) = setup(&root);
    let attempt = ExecutionId::new("proof-attempt").unwrap();
    store
        .reserve_attempt_proof(&source.session_id, "owner", &attempt)
        .unwrap();
    drop(store);
    let store = open(&root);
    assert!(matches!(
        store.commit_rerun(&request),
        Err(StoreError::InvocationConflict)
    ));
    missing(&store, &request.destination.session_id);
    assert!(
        store
            .settle_attempt_proof(&source.session_id, "foreign", &attempt)
            .is_err()
    );
    missing(&store, &request.destination.session_id);
    store
        .settle_attempt_proof(&source.session_id, "owner", &attempt)
        .unwrap();
    store.commit_rerun(&request).unwrap();
}
