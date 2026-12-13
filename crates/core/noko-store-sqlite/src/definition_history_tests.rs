use super::*;
use noko_sqlitex::turso::params;
use serde_json::json;

fn database() -> crate::test_db::TestDb {
    let conn = crate::test_db::TestDb::open_in_memory().unwrap();
    conn.execute_batch(SCHEMA).unwrap();
    conn
}

#[test]
fn pinned_abandoned_redo_remains_reconstructable() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "workflow", &json!({"v":"A"})).unwrap();
    let b = commit(&tx, "workflow", &json!({"v":"B"})).unwrap();
    pin_version(&tx, "session", b).unwrap();
    assert_eq!(undo(&tx, "workflow").unwrap(), Some(a));
    let abandoned = commit(&tx, "workflow", &json!({"v":"D"})).unwrap();
    assert_eq!(undo(&tx, "workflow").unwrap(), Some(a));
    let c = commit(&tx, "workflow", &json!({"v":"C"})).unwrap();
    retain_versions(&tx, &[c]).unwrap();
    assert_eq!(head(&tx, "workflow").unwrap(), Some(c));
    assert_eq!(reconstruct(&tx, b).unwrap(), json!({"v":"B"}));
    assert_eq!(reconstruct(&tx, c).unwrap(), json!({"v":"C"}));
    assert!(reconstruct(&tx, a).is_err());
    assert!(reconstruct(&tx, abandoned).is_err());
}

#[test]
fn corrupt_digest_missing_link_and_cycle_fail_closed() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "workflow", &json!({"v":1})).unwrap();
    let b = commit(&tx, "workflow", &json!({"v":2})).unwrap();
    pin_version(&tx, "session", b).unwrap();
    tx.connection()
        .execute(
            "UPDATE definition_versions SET digest='bad' WHERE id=?1",
            params![a],
        )
        .unwrap();
    assert!(matches!(
        reconstruct(&tx, b),
        Err(StoreError::DigestMismatch)
    ));
    assert!(retain_versions(&tx, &[b]).is_err());
    assert_eq!(head(&tx, "workflow").unwrap(), Some(b));
    let digest = canonical(&json!({"v":1})).unwrap().1;
    tx.connection()
        .execute(
            "UPDATE definition_versions SET digest=?2,parent_id=?1 WHERE id=?1",
            params![a, digest],
        )
        .unwrap();
    assert!(matches!(
        reconstruct(&tx, b),
        Err(StoreError::InvalidHistory(_))
    ));
    tx.connection()
        .execute(
            "UPDATE definition_versions SET parent_id=-1 WHERE id=?1",
            params![a],
        )
        .unwrap();
    assert!(matches!(
        reconstruct(&tx, b),
        Err(StoreError::InvalidHistory(_))
    ));
    assert_eq!(head(&tx, "workflow").unwrap(), Some(b));
    let pins: i64 = tx
        .connection()
        .query_row("SELECT count(*) FROM definition_pins", [], |r| r.get(0))
        .unwrap();
    assert_eq!(pins, 1);
}

#[test]
fn caller_rollback_restores_head_versions_and_pins() {
    let mut conn = database();
    let a;
    {
        let transaction = conn.transaction().unwrap();
        let tx = Tx::new(&transaction);
        a = commit(&tx, "workflow", &json!({"v":"A"})).unwrap();
        transaction.commit().unwrap();
    }
    {
        let transaction = conn.transaction().unwrap();
        let tx = Tx::new(&transaction);
        let b = commit(&tx, "workflow", &json!({"v":"B"})).unwrap();
        pin_version(&tx, "session", b).unwrap();
        retain_versions(&tx, &[b]).unwrap();
        drop(transaction);
    }
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    assert_eq!(head(&tx, "workflow").unwrap(), Some(a));
    assert_eq!(reconstruct(&tx, a).unwrap(), json!({"v":"A"}));
    let counts: (i64,i64) = tx.connection().query_row("SELECT (SELECT count(*) FROM definition_versions), (SELECT count(*) FROM definition_pins)", [], |r| Ok((r.get(0)?,r.get(1)?))).unwrap();
    assert_eq!(counts, (1, 0));
}

#[test]
fn redo_and_structural_diff() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "workflow", &json!({"a/b": 1})).unwrap();
    let b = commit(&tx, "workflow", &json!({"a/b": 2})).unwrap();
    assert_eq!(undo(&tx, "workflow").unwrap(), Some(a));
    assert_eq!(redo(&tx, "workflow").unwrap(), Some(b));
    assert_eq!(
        diff(&tx, a, b).unwrap(),
        vec![JsonChange {
            path: "/a~1b".into(),
            before: Some(json!(1)),
            after: Some(json!(2))
        }]
    );
}

#[test]
fn failed_commit_restores_changes_without_ending_caller_transaction() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "workflow", &json!({"v":"A"})).unwrap();
    tx.connection().execute_batch("CREATE TRIGGER fail_head BEFORE UPDATE ON definition_heads BEGIN SELECT RAISE(ABORT, 'injected'); END;").unwrap();
    assert!(commit(&tx, "workflow", &json!({"v":"B"})).is_err());
    assert_eq!(head(&tx, "workflow").unwrap(), Some(a));
    let count: i64 = tx
        .connection()
        .query_row("SELECT count(*) FROM definition_versions", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
    tx.connection()
        .execute_batch("DROP TRIGGER fail_head")
        .unwrap();
    pin_version(&tx, "session", a).unwrap();
    transaction.commit().unwrap();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM definition_pins", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn redirect_to_identical_content_is_detected() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "one", &json!({"v":1})).unwrap();
    let other = commit(&tx, "other", &json!({"v":1})).unwrap();
    let b = commit(&tx, "one", &json!({"v":2})).unwrap();
    assert_ne!(a, other);
    tx.connection()
        .execute(
            "UPDATE definition_versions SET parent_id=?2 WHERE id=?1",
            params![b, other],
        )
        .unwrap();
    assert!(matches!(
        reconstruct(&tx, b),
        Err(StoreError::DigestMismatch)
    ));
}

#[test]
fn conditional_history_is_scoped_and_rolls_back_on_conflict() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit_if_head(&tx, "one", None, &json!({"v": 1})).unwrap();
    let other = commit_if_head(&tx, "other", None, &json!({"v": "secret"})).unwrap();
    let b = commit_if_head(&tx, "one", Some(a), &json!({"v": 2})).unwrap();
    let revision_before_navigation = revision(&tx, "one").unwrap();
    assert_eq!(revision_before_navigation, 2);
    assert_eq!(history(&tx, "one", 1).unwrap(), vec![b]);
    assert!(reconstruct_for(&tx, "one", other).is_err());
    assert!(restore_if_head(&tx, "one", b, other).is_err());
    assert!(commit_if_head(&tx, "one", Some(a), &json!({"v": 3})).is_err());
    assert!(undo_if_head(&tx, "one", a).is_err());
    assert_eq!(head(&tx, "one").unwrap(), Some(b));
    assert_eq!(undo_if_head(&tx, "one", b).unwrap(), Some(a));
    assert_eq!(reconstruct_for(&tx, "one", b).unwrap(), json!({"v": 2}));
    assert!(redo_if_head(&tx, "one", b).is_err());
    assert_eq!(redo_if_head(&tx, "one", a).unwrap(), Some(b));
    assert_eq!(revision(&tx, "one").unwrap(), 4);
    assert!(require_revision(&tx, "one", revision_before_navigation).is_err());
    assert!(require_revision(&tx, "one", 4).is_ok());
    let restored = restore_if_head(&tx, "one", b, a).unwrap();
    assert_eq!(
        reconstruct_for(&tx, "one", restored).unwrap(),
        json!({"v": 1})
    );
    drop(transaction);
    let count: i64 = conn
        .query_row("SELECT count(*) FROM definition_versions", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(count, 0);
    let revisions: i64 = conn
        .query_row("SELECT count(*) FROM definition_revisions", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(revisions, 0);
}

#[test]
fn abandoned_ownership_survives_reopen_and_retention() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("history.sqlite");
    let mut conn = crate::test_db::TestDb::open(&path).unwrap();
    conn.execute_batch(SCHEMA).unwrap();
    let abandoned;
    let current;
    {
        let transaction = conn.transaction().unwrap();
        let tx = Tx::new(&transaction);
        let first = commit(&tx, "one", &json!({"v": 1})).unwrap();
        abandoned = commit(&tx, "one", &json!({"v": 2})).unwrap();
        assert_eq!(undo(&tx, "one").unwrap(), Some(first));
        current = commit(&tx, "one", &json!({"v": 3})).unwrap();
        assert!(reconstruct_for(&tx, "other", abandoned).is_err());
        transaction.commit().unwrap();
    }
    drop(conn);
    let mut conn = crate::test_db::TestDb::open(&path).unwrap();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    assert_eq!(
        reconstruct_for(&tx, "one", abandoned).unwrap(),
        json!({"v": 2})
    );
    assert!(reconstruct_for(&tx, "other", abandoned).is_err());
    retain_versions(&tx, &[current]).unwrap();
    let count: i64 = tx
        .connection()
        .query_row(
            "SELECT count(*) FROM definition_version_owners WHERE version_id=?1",
            params![abandoned],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn legacy_membership_is_recorded_before_branch_and_rollback_is_atomic() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let b = commit(&tx, "one", &json!({"v": 2})).unwrap();
    let orphan = commit(&tx, "other", &json!({"v": 9})).unwrap();
    assert_eq!(undo(&tx, "one").unwrap(), Some(a));
    tx.connection()
        .execute("DELETE FROM definition_version_owners", [])
        .unwrap();
    let new = commit(&tx, "one", &json!({"v": 3})).unwrap();
    assert_eq!(reconstruct_for(&tx, "one", b).unwrap(), json!({"v": 2}));
    assert!(reconstruct_for(&tx, "one", orphan).is_err());
    assert_eq!(reconstruct_for(&tx, "one", new).unwrap(), json!({"v": 3}));
    drop(transaction);
    let count: i64 = conn
        .query_row(
            "SELECT count(*) FROM definition_version_owners",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn unrelated_legacy_redo_cannot_be_attributed() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let a = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let b = commit(&tx, "other", &json!({"v": 2})).unwrap();
    tx.connection()
        .execute("DELETE FROM definition_version_owners", [])
        .unwrap();
    tx.connection()
        .execute(
            "INSERT INTO definition_redo(name,position,version_id) VALUES('one',1,?1)",
            params![b],
        )
        .unwrap();
    assert!(reconstruct_for(&tx, "one", b).is_err());
    assert!(commit_if_head(&tx, "one", Some(a), &json!({"v": 3})).is_err());
    assert_eq!(head(&tx, "one").unwrap(), Some(a));
}

#[test]
fn source_baseline_and_audit_rollback_and_retention() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let source = commit(&tx, "one", &json!({"v": 1})).unwrap();
    record_source(&tx, "one", source, "digest", "actor", "import", "import").unwrap();
    assert_eq!(
        source_baseline(&tx, "one").unwrap(),
        Some((source, "digest".into()))
    );
    let head = commit(&tx, "one", &json!({"v": 2})).unwrap();
    assert!(record_source(&tx, "one", source, "bad", "actor", "reason", "import").is_err());
    retain_versions(&tx, &[head]).unwrap();
    assert_eq!(
        reconstruct_for(&tx, "one", source).unwrap(),
        json!({"v": 1})
    );
    let audits: i64 = tx
        .connection()
        .query_row("SELECT count(*) FROM definition_audit", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(audits, 1);
    drop(transaction);
    let count: i64 = conn
        .query_row("SELECT count(*) FROM definition_versions", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn navigation_view_and_pin_changes_fence_revision() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let first = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let second = commit(&tx, "one", &json!({"v": 2})).unwrap();
    assert_eq!(undo(&tx, "one").unwrap(), Some(first));
    assert_eq!(
        history_with_redo(&tx, "one").unwrap(),
        (vec![first, second], 0)
    );
    let before = revision(&tx, "one").unwrap();
    pin_version(&tx, "session", second).unwrap();
    assert!(require_revision(&tx, "one", before).is_err());
    assert_eq!(pinned_for(&tx, "one").unwrap(), BTreeSet::from([second]));
    let after = revision(&tx, "one").unwrap();
    pin_version(&tx, "session", second).unwrap();
    assert_eq!(revision(&tx, "one").unwrap(), after);
    unpin_version(&tx, "session", second).unwrap();
    assert!(require_revision(&tx, "one", after).is_err());
}

#[test]
fn pinned_reads_check_ownership_and_propagate_corruption() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let one = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let other = commit(&tx, "other", &json!({"v": 2})).unwrap();
    pin_version(&tx, "session", one).unwrap();
    pin_version(&tx, "session", other).unwrap();
    assert_eq!(pinned_for(&tx, "one").unwrap(), BTreeSet::from([one]));
    tx.connection()
        .execute(
            "UPDATE definition_versions SET digest='corrupt' WHERE id=?1",
            params![other],
        )
        .unwrap();
    assert!(pinned_for(&tx, "one").is_err());
}

#[test]
fn scoped_removal_preserves_other_workflows_and_rejects_protected_versions() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let old = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let head = commit(&tx, "one", &json!({"v": 2})).unwrap();
    let other = commit(&tx, "other", &json!({"v": 3})).unwrap();
    assert!(remove_owned_versions(&tx, "one", &BTreeSet::from([head])).is_err());
    assert!(remove_owned_versions(&tx, "one", &BTreeSet::from([other])).is_err());
    remove_owned_versions(&tx, "one", &BTreeSet::from([old])).unwrap();
    assert_eq!(
        reconstruct_for(&tx, "other", other).unwrap(),
        json!({"v": 3})
    );
    assert_eq!(reconstruct_for(&tx, "one", head).unwrap(), json!({"v": 2}));
}

#[test]
fn retention_reconnects_surviving_ancestors() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let first = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let middle = commit(&tx, "one", &json!({"v": 2})).unwrap();
    let head = commit(&tx, "one", &json!({"v": 3})).unwrap();
    remove_owned_versions(&tx, "one", &BTreeSet::from([middle])).unwrap();
    assert_eq!(history(&tx, "one", 10).unwrap(), vec![head, first]);
    assert_eq!(undo(&tx, "one").unwrap(), Some(first));
    assert_eq!(redo(&tx, "one").unwrap(), Some(head));
}

#[test]
fn scoped_retention_prunes_redo_and_preserves_pinned_redo_navigation() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let first = commit(&tx, "one", &json!({"v": 1})).unwrap();
    let second = commit(&tx, "one", &json!({"v": 2})).unwrap();
    let third = commit(&tx, "one", &json!({"v": 3})).unwrap();
    assert_eq!(undo(&tx, "one").unwrap(), Some(second));
    assert_eq!(undo(&tx, "one").unwrap(), Some(first));
    pin_version(&tx, "session", third).unwrap();
    assert!(remove_owned_versions(&tx, "one", &BTreeSet::from([third])).is_err());
    assert_eq!(
        history_with_redo(&tx, "one").unwrap(),
        (vec![first, second, third], 0)
    );
    remove_owned_versions(&tx, "one", &BTreeSet::from([second])).unwrap();
    assert_eq!(
        history_with_redo(&tx, "one").unwrap(),
        (vec![first, third], 0)
    );
    assert_eq!(redo(&tx, "one").unwrap(), Some(third));
}

#[test]
fn audit_reads_are_scoped_bounded_and_indicate_retention() {
    let mut conn = database();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let first = commit(&tx, "one", &json!({"v": 1})).unwrap();
    record_audit(&tx, "one", first, "actor-one", "reason-one", "first").unwrap();
    let second = commit(&tx, "one", &json!({"v": 2})).unwrap();
    record_audit(&tx, "one", second, "actor-one", "reason-two", "second").unwrap();
    let other = commit(&tx, "two", &json!({"v": 3})).unwrap();
    record_audit(&tx, "two", other, "actor-two", "private", "other").unwrap();
    let records = audit_records(&tx, "one", 1).unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].operation, "second");
    assert!(records[0].retained);
    assert!(
        records[0]
            .created_at
            .as_deref()
            .is_some_and(|value| value.ends_with('Z'))
    );
    assert!(audit_records(&tx, "one", 0).unwrap().is_empty());
    assert!(audit_records(&tx, "one", 1001).is_err());
    retain_versions(&tx, &[second, other]).unwrap();
    let records = audit_records(&tx, "one", 10).unwrap();
    assert_eq!(records.len(), 2);
    assert_eq!(records[1].version_id, first);
    assert!(!records[1].retained);
    assert!(records.iter().all(|record| record.actor == "actor-one"));
}

#[test]
fn legacy_audit_timestamp_migration_keeps_unknown_dates() {
    let mut conn = database();
    conn.execute_batch("CREATE TABLE definition_audit (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, version_id INTEGER NOT NULL, actor TEXT NOT NULL, reason TEXT NOT NULL, operation TEXT NOT NULL);").unwrap();
    let transaction = conn.transaction().unwrap();
    let tx = Tx::new(&transaction);
    let id = commit(&tx, "workflow", &json!({"v": 1})).unwrap();
    tx.connection().execute("INSERT INTO definition_audit(name,version_id,actor,reason,operation) VALUES(?1,?2,?3,?4,?5)", params!["workflow", id, "actor", "reason", "old"]).unwrap();
    let old = audit_records(&tx, "workflow", 10).unwrap();
    assert_eq!(old[0].created_at, None);
    record_audit(&tx, "workflow", id, "actor", "reason", "new").unwrap();
    let records = audit_records(&tx, "workflow", 10).unwrap();
    assert!(
        records[0]
            .created_at
            .as_deref()
            .is_some_and(|value| value.ends_with('Z'))
    );
    assert_eq!(records[1].created_at, None);
}
