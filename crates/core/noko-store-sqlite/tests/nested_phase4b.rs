#![cfg(unix)]

use chrono::{TimeZone, Utc};
use noko_memory::digest::sha256_hex;
use noko_session::{
    ExecutionId, InvocationKey, MessageDeliveryKind, MessageLifecycleStatus, NestedInvocationKind,
    NestedInvocationPhase, NestedInvocationStore, NestedJournalUpdate, NestedPublicationCommit,
    NestedReservation, RuntimeTx, SessionId, SessionSnapshot, SessionStatus, SessionStore,
    SnapshotLoader, StoreError, WorkflowMessage,
};
use noko_store_sqlite::{SqliteStore, journal, schema};
use noko_workflow::model::{StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn open(root: &TempDir) -> SqliteStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap())
}

fn reservation() -> NestedReservation {
    let parent = SessionId::new("parent").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    NestedReservation {
        key: InvocationKey::derive(&parent, &execution, "branch"),
        parent_session_id: parent,
        source_step_execution_id: execution,
        branch_id: "branch".into(),
        kind: NestedInvocationKind::Fanout,
        child_session_id: SessionId::new("child").unwrap(),
        metadata: json!({}),
    }
}

fn snapshot(id: &str, parent: Option<&str>, seconds: i64) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let time = Utc.timestamp_opt(seconds, 0).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: parent.map(|s| SessionId::new(s).unwrap()),
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

fn message(key: &InvocationKey) -> WorkflowMessage {
    WorkflowMessage {
        communication_id: key.parent_communication_id().unwrap(),
        from_step_id: StepId::new("from").unwrap(),
        to_step_id: StepId::new("to").unwrap(),
        source_step_execution_id: ExecutionId::new("execution").unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Fanout,
        payload: json!({"result": 1}),
        created_order: 1,
        created_at: Utc.timestamp_opt(1, 0).unwrap(),
        transition_condition: None,
    }
}

#[test]
fn recovery_and_legacy_fences_survive_reopen() {
    let root = tempfile::tempdir().unwrap();
    let req = reservation();
    let store = open(&root);
    store.reserve(&req).unwrap();
    store
        .require_recovery(&req.key, "ambiguous_running_child")
        .unwrap();
    drop(store);
    let store = open(&root);
    let entry = NestedInvocationStore::load(&store, &req.key)
        .unwrap()
        .unwrap();
    assert_eq!(entry.phase, NestedInvocationPhase::RecoveryRequired);
    assert_eq!(
        entry.recovery_reason.as_deref(),
        Some("ambiguous_running_child")
    );
    assert!(matches!(
        store.ensure_child_allowed(&req.key),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(
        store
            .require_recovery(&req.key, "ambiguous_running_child")
            .unwrap(),
        entry
    );
    assert!(matches!(
        store.require_recovery(&req.key, "different"),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(
        NestedInvocationStore::load(&store, &req.key)
            .unwrap()
            .unwrap(),
        entry
    );
    store
        .transaction(|tx| {
            let legacy = json!({"reservation": req, "phase": "recoveryRequired"});
            tx.connection()
                .execute(
                    "UPDATE workflow_nested_invocations SET entry_json=?1 WHERE invocation_key=?2",
                    noko_sqlitex::turso::params![legacy.to_string(), req.key.0],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    drop(store);
    let store = open(&root);
    assert!(
        NestedInvocationStore::load(&store, &req.key)
            .unwrap()
            .unwrap()
            .is_fenced()
    );
    assert!(matches!(
        store.ensure_child_allowed(&req.key),
        Err(StoreError::InvocationConflict)
    ));
    let commit = NestedPublicationCommit {
        parent_snapshot: snapshot("parent", None, 1),
        update: NestedJournalUpdate::Deliver {
            key: req.key.clone(),
            message: message(&req.key),
        },
    };
    assert!(matches!(
        store.commit_nested_publication(&commit),
        Err(StoreError::InvocationConflict)
    ));
}

#[test]
fn terminal_commit_and_rollback_survive_reopen() {
    let root = tempfile::tempdir().unwrap();
    let req = reservation();
    let store = open(&root);
    store.reserve(&req).unwrap();
    let result: Result<(), StoreError> = store.immediate_transaction(|tx| {
        journal::record_child_terminal(tx, &req.key, &req.child_session_id, b"receipt")?;
        Err(StoreError::InvocationConflict)
    });
    assert!(result.is_err());
    drop(store);
    let store = open(&root);
    let entry = NestedInvocationStore::load(&store, &req.key)
        .unwrap()
        .unwrap();
    assert_eq!(entry.phase, NestedInvocationPhase::Prepared);
    assert_eq!(entry.terminal_receipt_digest, None);
    assert!(matches!(
        store.hydrate(&req.key, "terminal"),
        Err(StoreError::NotFound)
    ));
    store
        .record_child_terminal(&req.key, &req.child_session_id, b"receipt")
        .unwrap();
    drop(store);
    let store = open(&root);
    let entry = NestedInvocationStore::load(&store, &req.key)
        .unwrap()
        .unwrap();
    assert_eq!(entry.phase, NestedInvocationPhase::ChildTerminal);
    assert_eq!(
        entry.terminal_receipt_digest.as_deref(),
        Some(sha256_hex(b"receipt").as_str())
    );
    assert_eq!(store.hydrate(&req.key, "terminal").unwrap(), b"receipt");
    assert_eq!(
        store
            .record_child_terminal(&req.key, &req.child_session_id, b"receipt")
            .unwrap(),
        entry
    );
    assert!(matches!(
        store.record_child_terminal(&req.key, &req.child_session_id, b"other"),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(store.hydrate(&req.key, "terminal").unwrap(), b"receipt");
}

#[test]
fn publication_rollbacks_and_replays_are_atomic() {
    let root = tempfile::tempdir().unwrap();
    let req = reservation();
    let parent = snapshot("parent", None, 1);
    let reserve = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Reserve(req.clone()),
    };
    let store = open(&root);
    let rollback: Result<(), StoreError> = store.immediate_transaction(|tx| {
        journal::commit_nested_publication(tx, &reserve)?;
        Err(StoreError::InvocationConflict)
    });
    assert!(rollback.is_err());
    drop(store);
    let store = open(&root);
    assert!(matches!(
        store.load_snapshot(&parent.session_id),
        Err(StoreError::NotFound)
    ));
    assert!(
        NestedInvocationStore::load(&store, &req.key)
            .unwrap()
            .is_none()
    );
    assert!(store.commit_nested_publication(&reserve).unwrap());
    let msg = message(&req.key);
    let deliver = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Deliver {
            key: req.key.clone(),
            message: msg.clone(),
        },
    };
    let rollback: Result<(), StoreError> = store.immediate_transaction(|tx| {
        journal::commit_nested_publication(tx, &deliver)?;
        Err(StoreError::InvocationConflict)
    });
    assert!(rollback.is_err());
    drop(store);
    let store = open(&root);
    assert!(
        store
            .load_snapshot(&parent.session_id)
            .unwrap()
            .messages
            .is_empty()
    );
    assert_eq!(
        NestedInvocationStore::load(&store, &req.key)
            .unwrap()
            .unwrap()
            .phase,
        NestedInvocationPhase::Prepared
    );
    assert!(store.commit_nested_publication(&deliver).unwrap());
    drop(store);
    let store = open(&root);
    assert!(!store.commit_nested_publication(&deliver).unwrap());
    assert_eq!(
        store.load_snapshot(&parent.session_id).unwrap().messages,
        vec![msg.clone()]
    );
    let mut divergent = msg;
    divergent.payload = json!({"result": 2});
    let bad = NestedPublicationCommit {
        parent_snapshot: parent.clone(),
        update: NestedJournalUpdate::Deliver {
            key: req.key.clone(),
            message: divergent,
        },
    };
    assert!(matches!(
        store.commit_nested_publication(&bad),
        Err(StoreError::InvocationConflict)
    ));
    assert_eq!(
        store
            .load_snapshot(&parent.session_id)
            .unwrap()
            .messages
            .len(),
        1
    );
}

#[test]
fn shared_transaction_rollback_and_child_order() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute_batch("CREATE TABLE custom (value TEXT)")
                .unwrap();
            Ok(())
        })
        .unwrap();
    let parent = snapshot("parent", None, 1);
    let rollback: Result<(), StoreError> = store.immediate_transaction(|tx| {
        tx.connection()
            .execute("INSERT INTO custom VALUES ('value')", [])
            .unwrap();
        tx.save_snapshot_tx(&parent)?;
        Err(StoreError::InvocationConflict)
    });
    assert!(rollback.is_err());
    for child in [
        snapshot("z", Some("parent"), 2),
        snapshot("b", Some("parent"), 1),
        snapshot("a", Some("parent"), 1),
        snapshot("other", Some("other-parent"), 0),
    ] {
        store.save(&child).unwrap();
    }
    drop(store);
    let store = open(&root);
    assert!(matches!(
        store.load_snapshot(&parent.session_id),
        Err(StoreError::NotFound)
    ));
    store
        .transaction(|tx| {
            let count: i64 = tx
                .connection()
                .query_row("SELECT count(*) FROM custom", [], |row| row.get(0))
                .unwrap();
            assert_eq!(count, 0);
            Ok(())
        })
        .unwrap();
    let ids: Vec<_> = store
        .list_child_snapshots(&parent.session_id)
        .unwrap()
        .into_iter()
        .map(|s| s.session_id.to_string())
        .collect();
    assert_eq!(ids, ["a", "b", "z"]);
}

#[test]
fn strict_read_only_does_not_create_sidecars() {
    let root = tempfile::tempdir().unwrap();
    let store = open(&root);
    store.save(&snapshot("parent", None, 1)).unwrap();
    drop(store);
    let before: std::collections::BTreeSet<_> = std::fs::read_dir(root.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    let db = schema::open_strict_read_only(&root.path().canonicalize().unwrap()).unwrap();
    assert_eq!(db.user_version().unwrap(), 15);
    drop(db);
    let after: std::collections::BTreeSet<_> = std::fs::read_dir(root.path())
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    assert_eq!(before, after);
    let missing = tempfile::tempdir().unwrap();
    assert!(schema::open_strict_read_only(missing.path()).is_err());
    assert_eq!(std::fs::read_dir(missing.path()).unwrap().count(), 0);
}

#[test]
fn strict_read_only_reads_live_wal_without_mutating_root() {
    let root = tempfile::tempdir().unwrap();
    drop(open(&root));
    let writer = schema::open(&root.path().canonicalize().unwrap()).unwrap();
    writer.connection().execute_batch("PRAGMA wal_autocheckpoint=0; CREATE TABLE wal_probe(v); INSERT INTO wal_probe VALUES(42)").unwrap();
    let wal = root.path().join("runtime-message-log.sqlite-wal");
    assert!(std::fs::metadata(&wal).unwrap().len() > 0);
    let files = || -> std::collections::BTreeMap<_, _> {
        std::fs::read_dir(root.path())
            .unwrap()
            .map(|entry| {
                let entry = entry.unwrap();
                // The shared WAL index is live shared memory; pin it by presence only.
                let bytes = if entry.file_type().unwrap().is_dir()
                    || entry.file_name().to_string_lossy().ends_with("-tshm")
                {
                    None
                } else {
                    Some(std::fs::read(entry.path()).unwrap())
                };
                (entry.file_name(), bytes)
            })
            .collect()
    };
    let before = files();
    let read_only = schema::open_strict_read_only(&root.path().canonicalize().unwrap()).unwrap();
    assert_eq!(
        read_only
            .connection()
            .query_row("SELECT v FROM wal_probe", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        42
    );
    assert!(
        read_only
            .connection()
            .execute("INSERT INTO wal_probe VALUES(3)", ())
            .is_err()
    );
    assert_eq!(files(), before);
    drop(read_only);
    assert_eq!(files(), before);
    drop(writer);
}

#[test]
fn delivered_invocation_rejects_child_effects() {
    let root = tempfile::tempdir().unwrap();
    let req = reservation();
    let store = open(&root);
    store.reserve(&req).unwrap();
    store
        .transaction(|tx| {
            noko_store_sqlite::journal::advance(tx, &req.key, NestedInvocationPhase::Delivered)?;
            Ok(())
        })
        .unwrap();
    assert!(matches!(
        store.ensure_child_allowed(&req.key),
        Err(StoreError::InvocationConflict)
    ));
}
