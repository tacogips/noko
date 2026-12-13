#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::SessionExecutionLockRegistry,
    executor::{RecoveryError, SecondaryCleanup, resume_pending},
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
        execute_family,
    },
    family::{
        ByteKind, Family, FamilyPolicy, Scope, SessionMetadata, SessionStatus, plan_families,
    },
};
use noko_sqlitex::turso::Connection;
use std::collections::BTreeSet;
use test_db::TestDb;

struct Adapter {
    fail_delete: bool,
    fail_after: bool,
    active_lease: bool,
}
impl TaskStateReader for Adapter {
    fn sessions(&self, _: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let mut session = metadata();
        session.active_lease = self.active_lease;
        Ok(vec![session])
    }
}
impl BotRuntimeRowDeleter for Adapter {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapter {
    fn delete_family_tx(&self, c: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        c.execute("DELETE FROM cli_workflow_sessions", [])?;
        if self.fail_delete {
            return Err(FamilyExecutionError::Fault);
        }
        Ok(())
    }
}
impl RetentionFaultHook for Adapter {
    fn check(&self, point: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        if self.fail_after && matches!(point, RetentionFaultPoint::BeforeSecondaryCleanup) {
            return Err(FamilyExecutionError::Fault);
        }
        Ok(())
    }
}
struct Cleanup;
impl SecondaryCleanup for Cleanup {
    fn cleanup(&self, _: &str) -> Result<bool, RecoveryError> {
        Ok(true)
    }
}
fn metadata() -> SessionMetadata {
    SessionMetadata {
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
    }
}
#[test]
fn rollback_and_post_commit_restart_preserve_family_atomicity() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let conn = TestDb::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES ('s');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 1,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    };
    let plan = plan_families(vec![metadata()], &policy, 10).unwrap();
    for (fail_delete, fail_after) in [(true, false), (false, true)] {
        let adapter = Adapter {
            fail_delete,
            fail_after,
            active_lease: false,
        };
        let adapters = FamilyAdapters {
            reader: &adapter,
            bot_deleter: &adapter,
            family_deleter: &adapter,
            fault: &adapter,
        };
        assert!(matches!(
            execute_family(
                &registry,
                &plan.selected[0],
                &policy,
                10,
                &FamilyContext {
                    artifact_root: "a",
                    memory_root: "m",
                    pruned_at: "t"
                },
                &adapters,
                &Cleanup
            ),
            Err(FamilyExecutionError::Fault)
        ));
        let count: i64 = conn
            .query_row("SELECT count(*) FROM cli_workflow_sessions", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(count, i64::from(fail_delete));
    }
    let report = resume_pending(&registry, "a", "m", 1, &Cleanup).unwrap();
    assert_eq!(report.finalized, 1);
    let state: (i64, i64) = conn.query_row("SELECT cleanup_pending,payload_bytes FROM session_retention_tombstones WHERE session_id='s'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    assert_eq!(state, (0, 0));
}

#[test]
fn new_lease_aborts_admission_without_writes() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let conn = TestDb::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES ('s');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 1,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    };
    let plan = plan_families(vec![metadata()], &policy, 10).unwrap();
    let adapter = Adapter {
        fail_delete: false,
        fail_after: false,
        active_lease: true,
    };
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let result = execute_family(
        &registry,
        &plan.selected[0],
        &policy,
        10,
        &FamilyContext {
            artifact_root: "a",
            memory_root: "m",
            pruned_at: "t",
        },
        &adapters,
        &Cleanup,
    );
    assert!(matches!(
        result,
        Err(FamilyExecutionError::ChangedDuringAdmission)
    ));
    let count: i64 = conn
        .query_row("SELECT count(*) FROM cli_workflow_sessions", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(count, 1);
    let tombstones: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_retention_tombstones')", [], |r| r.get::<_, i64>(0).map(|v| v != 0)).unwrap();
    assert!(!tombstones);
}
