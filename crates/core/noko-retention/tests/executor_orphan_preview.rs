//! A dry run counts only the orphan locks that a live sweep would remove.
#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::SessionExecutionLockRegistry,
    executor::{RetentionRun, preview_orphan_locks},
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
    },
    family::{ByteKind, Family, FamilyPolicy, Scope, SessionMetadata},
    triggers::ensure_session_retention_tables,
};
use noko_sqlitex::turso::Connection;
use std::collections::BTreeSet;
use test_db::TestDb;

struct Adapters;
impl TaskStateReader for Adapters {
    fn sessions(&self, _: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        Ok(vec![])
    }
}
impl BotRuntimeRowDeleter for Adapters {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapters {
    fn delete_family_tx(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl RetentionFaultHook for Adapters {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}

#[test]
fn preview_counts_only_regular_lock_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let database = root.join("runtime.db");
    ensure_session_retention_tables(&TestDb::open(&database).unwrap()).unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    std::fs::write(locks.join("orphan.lock"), "").unwrap();
    std::fs::create_dir(locks.join("directory.lock")).unwrap();
    std::os::unix::fs::symlink(locks.join("orphan.lock"), locks.join("link.lock")).unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&locks, false, None).unwrap(), &database);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 1,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    };
    let adapter = Adapters;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "a",
        memory_root: "m",
        pruned_at: "t",
    };
    let report = preview_orphan_locks(&RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: true,
    })
    .unwrap();
    assert_eq!(report.selected_count, 1);
    assert_eq!(report.removed_count, 0);
}
