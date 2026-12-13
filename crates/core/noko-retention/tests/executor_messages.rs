#![cfg(unix)]
#[path = "executor_messages/scrub.rs"]
mod scrub;
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor::{RecoveryError, RetentionRun, SecondaryCleanup, run_retention},
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
    },
    family::{ByteKind, Family, FamilyPolicy, Scope, SessionMetadata, SessionStatus},
};
use noko_sqlitex::turso::Connection;
use std::collections::BTreeSet;
use test_db::TestDb;

struct Adapter;
impl TaskStateReader for Adapter {
    fn sessions(&self, c: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let mut s = c.prepare("SELECT session_id, (SELECT coalesce(sum(length(payload_json) + length(artifact_refs_json)),0) FROM workflow_messages WHERE workflow_execution_id=session_id) FROM cli_workflow_sessions")?;
        Ok(s.query_map([], |r| {
            let id: String = r.get(0)?;
            Ok(SessionMetadata {
                session_id: id.clone(),
                root_id: id,
                workflow_id: "w".into(),
                parent_id: None,
                statuses: vec![SessionStatus::Completed],
                updated_at: Some(1),
                result_bytes: 0,
                message_bytes: u64::try_from(r.get::<_, i64>(1)?).unwrap(),
                active_lease: false,
                active_task: false,
                pending_handover: false,
                pins: vec![],
            })
        })?
        .collect::<Result<Vec<_>, _>>()?)
    }
}
impl BotRuntimeRowDeleter for Adapter {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapter {
    fn delete_family_tx(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl RetentionFaultHook for Adapter {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
struct Cleanup;
impl SecondaryCleanup for Cleanup {
    fn cleanup(&self, _: &str) -> Result<bool, RecoveryError> {
        Ok(true)
    }
}
#[test]
fn preview_apply_and_tombstone_fence() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('s','abc','[]','1970-01-01 00:00:01'); CREATE TABLE workflow_message_payload_index(workflow_execution_id TEXT); INSERT INTO workflow_message_payload_index VALUES('s');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 10,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Messages,
    };
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "",
        memory_root: "",
        pruned_at: "now",
    };
    let mut run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: true,
    };
    let preview = run_retention(&run, &Cleanup).unwrap();
    assert_eq!(
        (
            preview.before_bytes,
            preview.remaining_bytes,
            preview.selected_families
        ),
        (5, 0, 1)
    );
    assert_eq!(
        c.query_row("SELECT count(*) FROM workflow_messages", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    run.dry_run = false;
    let report = run_retention(&run, &Cleanup).unwrap();
    assert_eq!((report.remaining_bytes, report.deleted_families), (0, 1));
    assert!(matches!(
        registry.acquire("s", false),
        Err(ExecutionLockError::MessagesRetired)
    ));
    assert!(
        c.execute(
            "INSERT INTO workflow_messages VALUES('s','x','[]','1970-01-01')",
            []
        )
        .is_err()
    );
    assert_eq!(
        c.query_row(
            "SELECT count(*) FROM workflow_message_payload_index",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
}

struct ChangeBeforeTx(std::path::PathBuf);
impl RetentionFaultHook for ChangeBeforeTx {
    fn check(&self, point: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        if matches!(point, RetentionFaultPoint::BeforeTransaction) {
            TestDb::open(&self.0)?
                .execute("UPDATE workflow_messages SET payload_json='changed'", [])?;
        }
        Ok(())
    }
}

#[test]
fn changed_admission_and_lock_contention_protect_rows() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('s','abc','[]','1970-01-01 00:00:01');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 10,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Messages,
    };
    let adapter = Adapter;
    let fault = ChangeBeforeTx(path);
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &fault,
    };
    let context = FamilyContext {
        artifact_root: "",
        memory_root: "",
        pruned_at: "now",
    };
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: false,
    };
    let lock = registry.acquire("s", false).unwrap();
    assert_eq!(run_retention(&run, &Cleanup).unwrap().execution_locked, 1);
    drop(lock);
    assert_eq!(
        run_retention(&run, &Cleanup)
            .unwrap()
            .changed_during_admission,
        1
    );
    assert_eq!(
        c.query_row("SELECT count(*) FROM workflow_messages", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn orphan_cleanup_and_interrupted_message_cleanup() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('s','abc','[]','1970-01-01 00:00:01'),('orphan','abc','[]','1970-01-01 00:00:01'); CREATE TABLE session_message_retention_tombstones(session_id TEXT PRIMARY KEY, pruned_at TEXT NOT NULL); INSERT INTO session_message_retention_tombstones VALUES('s','now');").unwrap();
    noko_retention::triggers::ensure_session_retention_tables(&c).unwrap();
    c.execute(
        "INSERT INTO session_retention_tombstones VALUES('orphan','w','orphan','now','','',0,0)",
        [],
    )
    .unwrap();
    c.execute(
        "INSERT INTO session_retention_tombstones VALUES('s','w','s','now','','',0,0)",
        [],
    )
    .unwrap();
    c.execute(
        "INSERT INTO workflow_messages VALUES('unknown','abc','[]','1970-01-01 00:00:01')",
        [],
    )
    .unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: Some(1),
        max_bytes: None,
        family_limit: 10,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Messages,
    };
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "",
        memory_root: "",
        pruned_at: "now",
    };
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: false,
    };
    let report = run_retention(&run, &Cleanup).unwrap();
    assert_eq!(report.deleted_families, 1);
    assert_eq!(
        c.query_row("SELECT count(*) FROM workflow_messages", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        c.query_row(
            "SELECT workflow_execution_id FROM workflow_messages",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "unknown"
    );
}

proptest::proptest! {
    #[test]
    fn byte_cap_selects_oldest_until_met(sizes in proptest::collection::vec(1_u16..100, 1..20), cap in 1_u64..2000) {
        let sessions: Vec<_> = sizes.iter().enumerate().map(|(i, size)| SessionMetadata { session_id: format!("{i:03}"), workflow_id: "w".into(), root_id: format!("{i:03}"), parent_id: None, statuses: vec![SessionStatus::Completed], updated_at: Some(i as i64), result_bytes: 0, message_bytes: u64::from(*size), active_lease: false, active_task: false, pending_handover: false, pins: vec![] }).collect();
        let policy = FamilyPolicy { max_age_seconds: None, max_bytes: Some(cap), family_limit: 100, scope: Scope::AllExcept(BTreeSet::new()), byte_kind: ByteKind::Messages };
        let plan = noko_retention::family::plan_families(sessions, &policy, 100).unwrap();
        let mut remaining: u64 = sizes.iter().map(|&v| u64::from(v)).sum();
        let mut selected = 0;
        for size in sizes { if remaining <= cap { break; } remaining -= u64::from(size); selected += 1; }
        proptest::prop_assert_eq!(plan.remaining_bytes, remaining);
        proptest::prop_assert_eq!(plan.selected.len(), selected);
    }
}

#[test]
fn byte_cap_replans_with_retired_orphan_bytes() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('live'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('live','abc','[]','1970-01-01 00:00:01'),('orphan','abc','[]','1970-01-01 00:00:02');").unwrap();
    noko_retention::triggers::ensure_session_retention_tables(&c).unwrap();
    c.execute(
        "INSERT INTO session_retention_tombstones VALUES('orphan','w','orphan','now','','',0,0)",
        [],
    )
    .unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let policy = FamilyPolicy {
        max_age_seconds: None,
        max_bytes: Some(5),
        family_limit: 10,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Messages,
    };
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "",
        memory_root: "",
        pruned_at: "now",
    };
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: 10,
        dry_run: false,
    };
    let report = run_retention(&run, &Cleanup).unwrap();
    assert_eq!(
        (
            report.deleted_families,
            report.changed_during_admission,
            report.remaining_bytes
        ),
        (1, 0, 5)
    );
    assert_eq!(
        c.query_row(
            "SELECT workflow_execution_id FROM workflow_messages",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "orphan"
    );
}
