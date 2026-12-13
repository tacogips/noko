#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    triggers::ensure_session_retention_tables,
};
use noko_sqlitex::turso::params;
use test_db::TestDb;

#[test]
fn contention_and_retirement_are_enforced() {
    let dir = tempfile::tempdir().unwrap();
    let root_path = dir.path().canonicalize().unwrap();
    let db_path = root_path.join("runtime.db");
    let conn = TestDb::open(&db_path).unwrap();
    ensure_session_retention_tables(&conn).unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root_path, false, None).unwrap(), &db_path);
    let guard = registry.acquire("live", false).unwrap();
    assert!(matches!(
        registry.acquire("live", false),
        Err(ExecutionLockError::Contended)
    ));
    drop(guard);
    assert!(registry.acquire("live", false).is_ok());
    assert!(matches!(
        registry.acquire("../bad", false),
        Err(ExecutionLockError::InvalidSession)
    ));
    for pending in [0, 1] {
        let id = format!("retired{pending}");
        conn.execute(
            "INSERT INTO session_retention_tombstones VALUES (?1,'w','r','t','a','m',0,?2)",
            params![&id, pending],
        )
        .unwrap();
        assert!(matches!(
            registry.acquire(&id, false),
            Err(ExecutionLockError::RetiredSession)
        ));
    }
    conn.execute(
        "INSERT INTO session_message_retention_tombstones(session_id,pruned_at) VALUES ('messages','t')",
        [],
    )
    .unwrap();
    assert!(matches!(
        registry.acquire("messages", false),
        Err(ExecutionLockError::MessagesRetired)
    ));
    assert!(registry.acquire("messages", true).is_ok());
}
