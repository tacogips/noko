#![cfg(unix)]

mod test_db;
use noko_sqlitex::turso::TransactionBehavior;
use noko_store_sqlite::Tx;
use noko_store_sqlite::policy::CURRENT_GENERATION;
use noko_work::error::WorkStoreError;
use noko_work::workstore::schema::initialize;
use std::os::unix::fs::PermissionsExt;
use test_db::TestDb;

#[test]
fn initializes_current_runtime_generation_and_preserves_stub_rows() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let path = root_path.join("runtime-message-log.sqlite");
    let mut db = noko_store_sqlite::schema::open(&root_path).unwrap();
    db.connection()
        .execute(
            "INSERT INTO work_attempts(session_id) VALUES ('legacy')",
            [],
        )
        .unwrap();
    db.connection()
        .execute(
            "INSERT INTO work_cancellations(session_id, pending, pending_handover) VALUES ('legacy', 1, 1)",
            [],
        )
        .unwrap();
    let transaction = db
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    initialize(&Tx::new(&transaction), &path).unwrap();
    transaction.commit().unwrap();
    let connection = db.connection();
    let generation: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .unwrap();
    assert_eq!(generation, i64::from(CURRENT_GENERATION));
    let session: String = connection
        .query_row(
            "SELECT session_id FROM work_attempts WHERE session_id='legacy'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(session, "legacy");
    let flags: (i64, i64) = connection
        .query_row(
            "SELECT pending, pending_handover FROM work_cancellations WHERE session_id='legacy'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(flags, (1, 1));
    let delete_action: String = connection.query_row("SELECT on_delete FROM pragma_foreign_key_list('work_leases') WHERE `table`='work_attempts'", [], |row| row.get(0)).unwrap();
    assert_eq!(delete_action, "CASCADE");
    assert!(
        noko_work::workstore::open_read_only(&root_path)
            .unwrap()
            .is_some()
    );
}

#[test]
fn incompatible_generation_is_rejected_without_mutating_database_bytes() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("runtime-message-log.sqlite");
    let mut connection = TestDb::open(&path).unwrap();
    connection.execute_batch("PRAGMA user_version = 99; CREATE TABLE marker (value TEXT); INSERT INTO marker VALUES ('untouched');").unwrap();
    drop(connection);
    let before = std::fs::read(&path).unwrap();
    connection = TestDb::open(&path).unwrap();
    let transaction = connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    assert!(matches!(
        initialize(&Tx::new(&transaction), &path),
        Err(WorkStoreError::IncompatibleSchemaGeneration {
            found: 99,
            expected,
            ..
        }) if expected == i64::from(CURRENT_GENERATION)
    ));
    drop(transaction);
    drop(connection);
    assert_eq!(std::fs::read(&path).unwrap(), before);
}
