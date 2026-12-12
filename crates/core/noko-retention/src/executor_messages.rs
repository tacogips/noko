//! Independent message retention with transactional tombstone admission.
use crate::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor::{RetentionExecutionError, RetentionReport, RetentionRun, protected_families},
    executor_family::{
        FamilyAdapters, FamilyContext, FamilyExecutionError, RetentionFaultPoint, TaskStateReader,
    },
    family::{Family, FamilyPolicy, Scope, SessionMetadata, SessionStatus, plan_families},
    triggers::ensure_session_retention_triggers,
};
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use rusqlite::{Connection, TransactionBehavior};
use std::collections::BTreeSet;
use tokio_util::sync::CancellationToken;

fn exists(conn: &Connection, table: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [table],
        |r| r.get(0),
    )
}
fn delete_messages(conn: &Connection, id: &str) -> rusqlite::Result<()> {
    for table in ["workflow_message_payload_index", "workflow_messages"] {
        if exists(conn, table)? {
            conn.execute(
                &format!("DELETE FROM {table} WHERE workflow_execution_id=?1"),
                [id],
            )?;
        }
    }
    Ok(())
}
fn policy(policy: &FamilyPolicy) -> FamilyPolicy {
    let mut p = policy.clone();
    p.scope = Scope::AllExcept(BTreeSet::new());
    p
}

/// Admit one unchanged family and remove its messages atomically.
pub fn execute_message_family(
    registry: &SessionExecutionLockRegistry,
    expected: &Family,
    policy_in: &FamilyPolicy,
    now: i64,
    context: &FamilyContext<'_>,
    adapters: &FamilyAdapters<'_>,
) -> Result<(), FamilyExecutionError> {
    let mut guards = Vec::new();
    let mut ids: Vec<_> = expected
        .members
        .iter()
        .map(|member| &member.session_id)
        .collect();
    ids.sort();
    for id in ids {
        guards.push(registry.acquire(id, false)?);
    }
    adapters
        .fault
        .check(RetentionFaultPoint::BeforeTransaction)?;
    let mut db = Database::open(
        registry.database(),
        OpenMode::ReadWriteCreate,
        &SqliteOptions::writable_default(),
        CancellationToken::new(),
    )?;
    db.connection().execute_batch("PRAGMA secure_delete=ON")?;
    let tx = db
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure_session_retention_triggers(&tx)?;
    let current = metadata(&tx, adapters.reader)?;
    let fresh = plan_families(current, &policy(policy_in), now)
        .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
    let actual = fresh
        .selected
        .iter()
        .find(|f| f.root_id == expected.root_id)
        .ok_or(FamilyExecutionError::ChangedDuringAdmission)?;
    if actual.members != expected.members || actual.bytes != expected.bytes {
        return Err(FamilyExecutionError::ChangedDuringAdmission);
    }
    for member in &actual.members {
        let bytes =
            i64::try_from(member.message_bytes).map_err(|_| FamilyExecutionError::InvalidBytes)?;
        tx.execute("INSERT INTO session_message_retention_tombstones(session_id,workflow_id,pruned_at,message_bytes) VALUES (?1,?2,?3,?4)", (&member.session_id, &member.workflow_id, context.pruned_at, bytes))?;
        delete_messages(&tx, &member.session_id)?;
    }
    tx.commit()?;
    drop(guards);
    Ok(())
}

/// Session metadata plus the ids the task-state reader reported, before tombstone-only
/// message sessions were appended.
fn metadata_with_reader_ids(
    conn: &Connection,
    reader: &dyn TaskStateReader,
) -> Result<(Vec<SessionMetadata>, BTreeSet<String>), FamilyExecutionError> {
    let mut sessions = reader.sessions(conn)?;
    let ids: BTreeSet<_> = sessions.iter().map(|s| s.session_id.clone()).collect();
    if !exists(conn, "workflow_messages")? || !exists(conn, "session_retention_tombstones")? {
        return Ok((sessions, ids));
    }
    let mut stmt = conn.prepare("PRAGMA table_info(workflow_messages)")?;
    let columns: BTreeSet<String> = stmt
        .query_map([], |r| r.get(1))?
        .collect::<Result<_, _>>()?;
    if ![
        "workflow_execution_id",
        "payload_json",
        "artifact_refs_json",
        "created_at",
    ]
    .iter()
    .all(|c| columns.contains(*c))
    {
        return Ok((sessions, ids));
    }
    let mut stmt = conn.prepare("SELECT m.workflow_execution_id, max(CAST(strftime('%s', m.created_at) AS INTEGER)), sum(length(CAST(m.payload_json AS BLOB)) + length(CAST(m.artifact_refs_json AS BLOB))), t.workflow_id FROM workflow_messages m JOIN session_retention_tombstones t ON t.session_id=m.workflow_execution_id GROUP BY m.workflow_execution_id, t.workflow_id")?;
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, Option<i64>>(1)?,
            r.get::<_, Option<i64>>(2)?,
            r.get::<_, String>(3)?,
        ))
    })?;
    for row in rows {
        let (id, updated, bytes, workflow_id) = row?;
        if ids.contains(&id) {
            continue;
        }
        let bytes =
            u64::try_from(bytes.unwrap_or(0)).map_err(|_| FamilyExecutionError::InvalidBytes)?;
        sessions.push(SessionMetadata {
            session_id: id.clone(),
            workflow_id,
            root_id: id,
            parent_id: None,
            statuses: vec![SessionStatus::Completed],
            updated_at: updated,
            result_bytes: 0,
            message_bytes: bytes,
            active_lease: false,
            active_task: false,
            pending_handover: false,
            pins: vec![],
        });
    }
    Ok((sessions, ids))
}

fn metadata(
    conn: &Connection,
    reader: &dyn TaskStateReader,
) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
    Ok(metadata_with_reader_ids(conn, reader)?.0)
}

/// Preview or execute the independent messages category.
pub fn run_messages(run: &RetentionRun<'_>) -> Result<RetentionReport, RetentionExecutionError> {
    if !run.registry.database().try_exists()? {
        return Ok(RetentionReport::default());
    }
    let read = || {
        Database::open(
            run.registry.database(),
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new(),
        )
    };
    let db = read()?;
    if !exists(db.connection(), "workflow_runtime_snapshots")?
        && !exists(db.connection(), "cli_workflow_sessions")?
    {
        return Err(RetentionExecutionError::ForeignDatabase);
    }
    drop(db);
    if !run.dry_run {
        recover_tombstoned_messages(run)?;
    }
    let db = read()?;
    let (sessions, actual_ids) = metadata_with_reader_ids(db.connection(), run.adapters.reader)?;
    let plan = plan_families(sessions, &policy(run.policy), run.now)
        .map_err(|_| RetentionExecutionError::InvalidPolicyOrMetadata)?;
    let mut report = RetentionReport {
        before_bytes: plan.before_bytes,
        remaining_bytes: plan.remaining_bytes,
        work_limit_reached: plan.work_limit_reached,
        selected_families: plan.selected.len(),
        protected_families: plan.protected.len(),
        selected_bytes: plan.selected.iter().map(|family| family.bytes).sum(),
        protected: protected_families(&plan.protected),
        ..RetentionReport::default()
    };
    drop(db);
    if !run.dry_run {
        for family in &plan.selected {
            let orphan = family
                .members
                .iter()
                .all(|m| !actual_ids.contains(&m.session_id));
            let result = if orphan {
                execute_orphan(run, family)
            } else {
                execute_message_family(
                    run.registry,
                    family,
                    run.policy,
                    run.now,
                    run.context,
                    run.adapters,
                )
            };
            match result {
                Ok(()) => {
                    report.deleted_families += 1;
                    report.removed_bytes = report.removed_bytes.saturating_add(family.bytes);
                    report.orphan_sessions += usize::from(orphan);
                }
                Err(FamilyExecutionError::Lock(
                    ExecutionLockError::Contended
                    | ExecutionLockError::MessagesRetired
                    | ExecutionLockError::RetiredSession,
                )) => {
                    report.execution_locked += 1;
                    report.keep(family, "executionLocked");
                }
                Err(FamilyExecutionError::ChangedDuringAdmission) => {
                    report.changed_during_admission += 1;
                    report.keep(family, "changedDuringAdmission");
                }
                Err(e) => return Err(e.into()),
            }
        }
        let db = read()?;
        report.remaining_bytes = plan_families(
            metadata(db.connection(), run.adapters.reader)?,
            &policy(run.policy),
            run.now,
        )
        .map_err(|_| RetentionExecutionError::InvalidPolicyOrMetadata)?
        .before_bytes;
    }
    report.cap_achieved = run
        .policy
        .max_bytes
        .is_none_or(|cap| report.remaining_bytes <= cap);
    Ok(report)
}

fn execute_orphan(run: &RetentionRun<'_>, family: &Family) -> Result<(), FamilyExecutionError> {
    let id = &family.root_id;
    let _guard = run.registry.acquire_file(id)?;
    run.adapters
        .fault
        .check(RetentionFaultPoint::BeforeTransaction)?;
    let mut db = Database::open(
        run.registry.database(),
        OpenMode::ReadWriteCreate,
        &SqliteOptions::writable_default(),
        CancellationToken::new(),
    )?;
    db.connection().execute_batch("PRAGMA secure_delete=ON")?;
    let tx = db
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure_session_retention_triggers(&tx)?;
    let retired: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM session_retention_tombstones WHERE session_id=?1)",
        [id],
        |r| r.get(0),
    )?;
    if !retired
        || run
            .adapters
            .reader
            .sessions(&tx)?
            .iter()
            .any(|s| s.session_id == *id)
    {
        return Err(FamilyExecutionError::ChangedDuringAdmission);
    }
    let (updated, bytes): (Option<i64>, Option<i64>) = tx.query_row(
        "SELECT max(CAST(strftime('%s', created_at) AS INTEGER)), sum(length(CAST(payload_json AS BLOB)) + length(CAST(artifact_refs_json AS BLOB))) FROM workflow_messages WHERE workflow_execution_id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    if updated != family.updated_at
        || bytes.and_then(|b| u64::try_from(b).ok()) != Some(family.bytes)
    {
        return Err(FamilyExecutionError::ChangedDuringAdmission);
    }
    delete_messages(&tx, id)?;
    tx.commit()?;
    Ok(())
}

// A prior interrupted or legacy cleanup may leave rows behind a durable fence.
fn recover_tombstoned_messages(run: &RetentionRun<'_>) -> Result<(), RetentionExecutionError> {
    let db = Database::open(
        run.registry.database(),
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )?;
    if !exists(db.connection(), "session_message_retention_tombstones")?
        || !exists(db.connection(), "workflow_messages")?
    {
        return Ok(());
    }
    let mut statement = db.connection().prepare("SELECT DISTINCT t.session_id FROM session_message_retention_tombstones t JOIN workflow_messages m ON m.workflow_execution_id=t.session_id ORDER BY t.session_id LIMIT ?1")?;
    let ids = statement
        .query_map(
            [i64::try_from(run.policy.family_limit).unwrap_or(i64::MAX)],
            |r| r.get::<_, String>(0),
        )?
        .collect::<Result<Vec<_>, _>>()?;
    drop(statement);
    drop(db);
    for id in ids {
        let _guard = match run.registry.acquire_file(&id) {
            Ok(g) => g,
            Err(ExecutionLockError::Contended) => continue,
            Err(e) => return Err(FamilyExecutionError::Lock(e).into()),
        };
        let mut db = Database::open(
            run.registry.database(),
            OpenMode::ReadWriteCreate,
            &SqliteOptions::writable_default(),
            CancellationToken::new(),
        )?;
        db.connection().execute_batch("PRAGMA secure_delete=ON")?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let message_retired: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM session_message_retention_tombstones WHERE session_id=?1)",
            [&id],
            |r| r.get(0),
        )?;
        if message_retired {
            delete_messages(&tx, &id)?;
        }
        tx.commit()?;
    }
    Ok(())
}
