#![cfg(unix)]
mod test_db;
use noko_fsafe::Root;
use noko_retention::{
    config::CategoryPolicy,
    exec_lock::SessionExecutionLockRegistry,
    executor::{RecoveryError, SecondaryCleanup},
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
    },
    executor_policy::{PolicyRetentionRun, run_policy},
    family::{Family, SessionMetadata, SessionStatus},
};
use noko_sqlitex::turso::Connection;
use test_db::TestDb;

struct Adapter;
impl TaskStateReader for Adapter {
    fn sessions(&self, c: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let mut statement = c.prepare("SELECT session_id, (SELECT coalesce(sum(length(payload_json)+length(artifact_refs_json)),0) FROM workflow_messages WHERE workflow_execution_id=session_id) FROM cli_workflow_sessions")?;
        Ok(statement
            .query_map([], |row| {
                let id: String = row.get(0)?;
                Ok(SessionMetadata {
                    session_id: id.clone(),
                    workflow_id: "w".into(),
                    root_id: id,
                    parent_id: None,
                    statuses: vec![SessionStatus::Completed],
                    updated_at: Some(1),
                    result_bytes: 7,
                    message_bytes: u64::try_from(row.get::<_, i64>(1)?).unwrap(),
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
    fn delete_family_tx(&self, c: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        c.execute_batch("DELETE FROM workflow_messages; DELETE FROM cli_workflow_sessions")?;
        Ok(())
    }
    fn delete_family_preserving_messages_tx(
        &self,
        c: &Connection,
        _: &Family,
    ) -> Result<(), FamilyExecutionError> {
        c.execute_batch("DELETE FROM cli_workflow_sessions")?;
        Ok(())
    }
}
impl RetentionFaultHook for Adapter {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SecondaryCleanup for Adapter {
    fn cleanup(&self, _: &str) -> Result<bool, RecoveryError> {
        Ok(true)
    }
}

#[test]
fn independent_policy_preview_and_results_retirement_preserve_messages() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('s','abc','[]','1970-01-01 00:00:01');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "a",
        memory_root: "m",
        pruned_at: "now",
    };
    let results = CategoryPolicy {
        max_age_days: Some(1),
        ..CategoryPolicy::default()
    };
    let messages = CategoryPolicy {
        max_age_days: Some(4),
        ..CategoryPolicy::default()
    };
    let mut run = PolicyRetentionRun {
        registry: &registry,
        results: Some(&results),
        messages: Some(&messages),
        family_limit: 10,
        context: &context,
        adapters: &adapters,
        now: 172_800,
        dry_run: true,
    };
    let preview = run_policy(&run, &adapter).unwrap();
    assert_eq!(preview.results.unwrap().before_bytes, 7);
    assert_eq!(preview.messages.unwrap().before_bytes, 5);
    assert_eq!(
        c.query_row("SELECT count(*) FROM cli_workflow_sessions", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    run.dry_run = false;
    let report = run_policy(&run, &adapter).unwrap();
    assert_eq!(report.results.unwrap().deleted_families, 1);
    assert_eq!(report.messages.unwrap().before_bytes, 5);
    assert_eq!(
        c.query_row("SELECT count(*) FROM workflow_messages", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    run.now = 500_000;
    let report = run_policy(&run, &adapter).unwrap();
    let messages = report.messages.unwrap();
    assert_eq!(
        (
            messages.deleted_families,
            messages.remaining_bytes,
            messages.changed_during_admission
        ),
        (1, 0, 0)
    );
    assert_eq!(
        c.query_row("SELECT count(*) FROM workflow_messages", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn messages_retired_session_can_later_retire_results() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let path = root.join("runtime.db");
    let c = TestDb::open(&path).unwrap();
    c.execute_batch("CREATE TABLE cli_workflow_sessions(session_id TEXT); INSERT INTO cli_workflow_sessions VALUES('s'); CREATE TABLE workflow_messages(workflow_execution_id TEXT, payload_json TEXT, artifact_refs_json TEXT, created_at TEXT); INSERT INTO workflow_messages VALUES('s','abc','[]','1970-01-01 00:00:01');").unwrap();
    let registry =
        SessionExecutionLockRegistry::new(Root::open(&root, false, None).unwrap(), &path);
    let adapter = Adapter;
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let context = FamilyContext {
        artifact_root: "a",
        memory_root: "m",
        pruned_at: "now",
    };
    let results = CategoryPolicy {
        max_age_days: Some(4),
        ..CategoryPolicy::default()
    };
    let messages = CategoryPolicy {
        max_age_days: Some(1),
        ..CategoryPolicy::default()
    };
    let mut run = PolicyRetentionRun {
        registry: &registry,
        results: Some(&results),
        messages: Some(&messages),
        family_limit: 10,
        context: &context,
        adapters: &adapters,
        now: 172_800,
        dry_run: false,
    };
    let first = run_policy(&run, &adapter).unwrap();
    assert_eq!(first.messages.unwrap().deleted_families, 1);
    assert_eq!(first.results.unwrap().deleted_families, 0);
    run.now = 500_000;
    let second = run_policy(&run, &adapter).unwrap();
    let report = second.results.unwrap();
    assert_eq!((report.deleted_families, report.execution_locked), (1, 0));
    assert_eq!(
        c.query_row("SELECT count(*) FROM cli_workflow_sessions", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}
