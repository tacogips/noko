#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor::{RecoveryError, SecondaryCleanup, resume_pending},
    triggers::ensure_session_retention_tables,
};
use test_db::TestDb;

struct Cleanup(bool);
impl SecondaryCleanup for Cleanup {
    fn cleanup(&self, _: &str) -> Result<bool, RecoveryError> {
        Ok(self.0)
    }
}

#[test]
fn pending_recovery_is_locked_root_checked_and_restartable() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let database = root.join("runtime.db");
    let conn = TestDb::open(&database).unwrap();
    ensure_session_retention_tables(&conn).unwrap();
    let locks =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &database);
    let held = locks.acquire("one", false).unwrap();
    conn.execute(
        "INSERT INTO session_retention_tombstones VALUES ('one','w','one','t','a','m',10,1)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO session_retention_tombstones VALUES ('two','w','two','t','other','m',10,1)",
        [],
    )
    .unwrap();
    let report = resume_pending(&locks, "a", "m", 10, &Cleanup(true)).unwrap();
    assert_eq!(
        (report.execution_locked, report.pending_roots_mismatch),
        (1, 1)
    );
    drop(held);
    let report = resume_pending(&locks, "a", "m", 10, &Cleanup(false)).unwrap();
    assert_eq!(report.secondary_ownership_changed, 1);
    let report = resume_pending(&locks, "a", "m", 10, &Cleanup(true)).unwrap();
    assert_eq!(report.finalized, 1);
    let state: (i64, i64) = conn.query_row("SELECT cleanup_pending,payload_bytes FROM session_retention_tombstones WHERE session_id='one'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    assert_eq!(state, (0, 0));
    assert!(matches!(
        locks.acquire("one", false),
        Err(ExecutionLockError::RetiredSession)
    ));
}
