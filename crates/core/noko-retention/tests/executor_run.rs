#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::SessionExecutionLockRegistry,
    executor::{
        RecoveryError, RetentionExecutionError, RetentionRun, SecondaryCleanup, run_retention,
    },
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
    },
    family::{ByteKind, Family, FamilyPolicy, Scope, SessionMetadata, SessionStatus},
    triggers::ensure_session_retention_tables,
};
use noko_sqlitex::turso::Connection;
use std::collections::BTreeSet;
use test_db::TestDb;

struct Adapters;
impl TaskStateReader for Adapters {
    fn sessions(&self, conn: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let exists: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM cli_workflow_sessions WHERE session_id='s')",
            [],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )?;
        Ok(if exists {
            vec![SessionMetadata {
                session_id: "s".into(),
                workflow_id: "w".into(),
                root_id: "s".into(),
                parent_id: None,
                statuses: vec![SessionStatus::Completed],
                updated_at: Some(1),
                result_bytes: 5,
                message_bytes: 0,
                active_lease: false,
                active_task: false,
                pending_handover: false,
                pins: vec![],
            }]
        } else {
            vec![]
        })
    }
}
impl BotRuntimeRowDeleter for Adapters {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapters {
    fn delete_family_tx(&self, c: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        c.execute("DELETE FROM cli_workflow_sessions WHERE session_id='s'", [])?;
        Ok(())
    }
}
impl RetentionFaultHook for Adapters {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SecondaryCleanup for Adapters {
    fn cleanup(&self, _: &str) -> Result<bool, RecoveryError> {
        Ok(true)
    }
}

#[test]
fn dry_run_is_read_only_and_live_run_skips_mismatched_pending() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let conn = TestDb::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES ('s');").unwrap();
    ensure_session_retention_tables(&conn).unwrap();
    conn.execute("INSERT INTO session_retention_tombstones VALUES ('retired','w','retired','t','other','m',3,1)", []).unwrap();
    drop(conn);
    std::fs::write(root.join("orphan.lock"), "").unwrap();
    std::fs::write(root.join("retired.lock"), "").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: Some(1),
        family_limit: 2,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    };
    let a = Adapters;
    let adapters = FamilyAdapters {
        reader: &a,
        bot_deleter: &a,
        family_deleter: &a,
        fault: &a,
    };
    let context = FamilyContext {
        artifact_root: "a",
        memory_root: "m",
        pruned_at: "t",
    };
    let mut run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: true,
    };
    let before = std::fs::read(&path).unwrap();
    // Turso leaves its WAL sidecar after close; a preview must not touch it.
    let wal_before = std::fs::read(root.join("runtime.db-wal")).ok();
    let report = run_retention(&run, &a).unwrap();
    assert_eq!(report.pending_cleanup_count, 1);
    assert!(!report.physical_scrub_pending);
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert_eq!(std::fs::read(root.join("runtime.db-wal")).ok(), wal_before);
    assert!(!root.join("runtime.db-shm").exists());
    assert!(!root.join("s.lock").exists());
    assert!(root.join("orphan.lock").exists());
    run.dry_run = false;
    let report = run_retention(&run, &a).unwrap();
    assert_eq!(report.pending_roots_mismatch, 1);
    assert_eq!(report.deleted_families, 1);
    assert_eq!(report.orphan_locks_removed, 1);
    assert!(!root.join("orphan.lock").exists());
    assert!(root.join("retired.lock").exists());
    assert_eq!(report.pending_cleanup_count, 1);
    assert!(!report.cap_achieved);
}

#[test]
fn missing_and_foreign_databases_do_not_mutate() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 1,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    };
    let a = Adapters;
    let adapters = FamilyAdapters {
        reader: &a,
        bot_deleter: &a,
        family_deleter: &a,
        fault: &a,
    };
    let context = FamilyContext {
        artifact_root: "a",
        memory_root: "m",
        pruned_at: "t",
    };
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: false,
    };
    assert_eq!(run_retention(&run, &a).unwrap().deleted_families, 0);
    assert!(!path.exists());
    TestDb::open(&path)
        .unwrap()
        .execute_batch("CREATE TABLE foreign_table(x)")
        .unwrap();
    let before = std::fs::read(&path).unwrap();
    assert!(matches!(
        run_retention(&run, &a),
        Err(RetentionExecutionError::ForeignDatabase)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
}
