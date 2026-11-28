use super::*;
use rusqlite::Connection;
use serde_json::json;

fn database() -> Connection {
    let conn = Connection::open_in_memory().unwrap();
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
            [a],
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
            [a],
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
        transaction.rollback().unwrap();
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
