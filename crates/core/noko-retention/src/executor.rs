//! Recovery of interrupted secondary cleanup.
use crate::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor_family::{
        FamilyAdapters, FamilyContext, FamilyExecutionError, RetentionFaultPoint, execute_family,
    },
    family::{ByteKind, FamilyPolicy, TerminalRetentionPlan, plan_families},
};
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use rusqlite::TransactionBehavior;
use tokio_util::sync::CancellationToken;

/// Secondary cleanup must be idempotent and use descriptor-pinned roots.
pub trait SecondaryCleanup {
    /// Return false if ownership changed and cleanup must remain pending.
    fn cleanup(&self, session_id: &str) -> Result<bool, RecoveryError>;
}

/// Summary of attempted pending tombstones.
#[derive(Debug, Default)]
pub struct RecoveryReport {
    pub finalized: usize,
    pub pending_roots_mismatch: usize,
    pub execution_locked: usize,
    pub secondary_ownership_changed: usize,
}

/// Pending cleanup failed without clearing its tombstone.
#[derive(Debug, thiserror::Error)]
pub enum RecoveryError {
    #[error(transparent)]
    Lock(#[from] ExecutionLockError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error("pending tombstone changed before finalization")]
    Changed,
}

/// Read-only preview or bounded live execution result.
#[derive(Debug, Default)]
pub struct RetentionReport {
    pub before_bytes: u64,
    pub remaining_bytes: u64,
    pub pending_cleanup_count: u64,
    pub resumed: usize,
    pub deleted_families: usize,
    pub execution_locked: usize,
    pub changed_during_admission: usize,
    pub pending_roots_mismatch: usize,
    pub secondary_ownership_changed: usize,
    pub orphan_locks_removed: usize,
    pub work_limit_reached: bool,
    pub cap_achieved: bool,
}

/// Inputs for a retention run.
pub struct RetentionRun<'a> {
    pub registry: &'a SessionExecutionLockRegistry,
    pub policy: &'a FamilyPolicy,
    pub context: &'a FamilyContext<'a>,
    pub adapters: &'a FamilyAdapters<'a>,
    pub now: i64,
    pub dry_run: bool,
}

/// Errors from planning or executing a bounded retention run.
#[derive(Debug, thiserror::Error)]
pub enum RetentionExecutionError {
    #[error(transparent)]
    Family(#[from] FamilyExecutionError),
    #[error(transparent)]
    Recovery(#[from] RecoveryError),
    #[error(transparent)]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Fs(#[from] noko_fsafe::FsafeError),
    #[error("foreign database")]
    ForeignDatabase,
    #[error("invalid retention policy or metadata")]
    InvalidPolicyOrMetadata,
    #[error("message-only retention is not implemented")]
    MessageOnly,
}

fn read_plan(
    run: &RetentionRun<'_>,
) -> Result<Option<(TerminalRetentionPlan, u64)>, RetentionExecutionError> {
    if !run.registry.database().try_exists()? {
        return Ok(None);
    }
    let db = Database::open(
        run.registry.database(),
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )?;
    let conn = db.connection();
    let recognized: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name IN ('workflow_runtime_snapshots','cli_workflow_sessions'))", [], |r| r.get(0))?;
    if !recognized {
        return Err(RetentionExecutionError::ForeignDatabase);
    }
    let has_tombstones: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_retention_tombstones')", [], |r| r.get(0))?;
    let pending: i64 = if has_tombstones {
        conn.query_row(
            "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1",
            [],
            |r| r.get(0),
        )?
    } else {
        0
    };
    let plan = plan_families(run.adapters.reader.sessions(conn)?, run.policy, run.now)
        .map_err(|_| RetentionExecutionError::InvalidPolicyOrMetadata)?;
    Ok(Some((
        plan,
        u64::try_from(pending).map_err(|_| RetentionExecutionError::InvalidPolicyOrMetadata)?,
    )))
}

/// Preview or execute bounded results retention, resuming prior cleanup first.
pub fn run_retention(
    run: &RetentionRun<'_>,
    cleanup: &impl SecondaryCleanup,
) -> Result<RetentionReport, RetentionExecutionError> {
    if matches!(run.policy.byte_kind, ByteKind::Messages) {
        return Err(RetentionExecutionError::MessageOnly);
    }
    let Some((initial, pending)) = read_plan(run)? else {
        return Ok(RetentionReport::default());
    };
    let mut report = RetentionReport {
        before_bytes: initial.before_bytes,
        remaining_bytes: initial.remaining_bytes,
        pending_cleanup_count: pending,
        work_limit_reached: initial.work_limit_reached,
        ..RetentionReport::default()
    };
    if run.dry_run {
        report.cap_achieved = run
            .policy
            .max_bytes
            .is_none_or(|cap| report.remaining_bytes <= cap)
            && pending == 0;
        return Ok(report);
    }
    let mut budget = run.policy.family_limit;
    if pending != 0 {
        let recovered = resume_pending(
            run.registry,
            run.context.artifact_root,
            run.context.memory_root,
            budget,
            cleanup,
        )?;
        let attempted = recovered.finalized
            + recovered.pending_roots_mismatch
            + recovered.execution_locked
            + recovered.secondary_ownership_changed;
        budget = budget.saturating_sub(attempted);
        report.resumed = recovered.finalized;
        report.pending_roots_mismatch = recovered.pending_roots_mismatch;
        report.execution_locked = recovered.execution_locked;
        report.secondary_ownership_changed = recovered.secondary_ownership_changed;
    }
    let Some((current, _)) = read_plan(run)? else {
        return Ok(report);
    };
    for family in current.selected.iter().take(budget) {
        match execute_family(
            run.registry,
            family,
            run.policy,
            run.now,
            run.context,
            run.adapters,
            cleanup,
        ) {
            Ok(()) => report.deleted_families += 1,
            Err(FamilyExecutionError::Lock(ExecutionLockError::Contended)) => {
                report.execution_locked += 1
            }
            Err(FamilyExecutionError::ChangedDuringAdmission) => {
                report.changed_during_admission += 1
            }
            Err(error) => return Err(error.into()),
        }
    }
    report.work_limit_reached |= current.selected.len() > budget;
    report.orphan_locks_removed = sweep_orphan_locks(run, 1000)?;
    run.adapters
        .fault
        .check(RetentionFaultPoint::BeforeFinalCompaction)?;
    let compact = Database::open(
        run.registry.database(),
        OpenMode::ReadWriteCreate,
        &SqliteOptions::writable_default(),
        CancellationToken::new(),
    )?;
    compact
        .connection()
        .execute_batch("PRAGMA incremental_vacuum(64); PRAGMA wal_checkpoint(PASSIVE);")?;
    drop(compact);
    if let Some((final_plan, final_pending)) = read_plan(run)? {
        report.remaining_bytes = final_plan.before_bytes;
        report.pending_cleanup_count = final_pending;
    }
    report.cap_achieved = run
        .policy
        .max_bytes
        .is_none_or(|cap| report.remaining_bytes <= cap)
        && report.pending_cleanup_count == 0;
    Ok(report)
}

fn sweep_orphan_locks(
    run: &RetentionRun<'_>,
    limit: usize,
) -> Result<usize, RetentionExecutionError> {
    let root = run.registry.locks_root();
    let mut removed = 0;
    for name in root.names_at("")?.into_iter().take(limit) {
        let Some(id) = name.strip_suffix(".lock").filter(|id| !id.is_empty()) else {
            continue;
        };
        let Ok(before) = root.stat_at(&name) else {
            continue;
        };
        if before.info.kind != noko_fsafe::FileKind::Regular {
            continue;
        }
        let guard = match run.registry.acquire_file(id) {
            Ok(guard) => guard,
            Err(
                ExecutionLockError::Contended
                | ExecutionLockError::InvalidSession
                | ExecutionLockError::IdentityChanged,
            ) => continue,
            Err(e) => return Err(FamilyExecutionError::Lock(e).into()),
        };
        let Ok(current) = root.stat_at(&name) else {
            continue;
        };
        if current.info.identity != before.info.identity
            || current.info.kind != noko_fsafe::FileKind::Regular
        {
            continue;
        }
        let db = Database::open(
            run.registry.database(),
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new(),
        )?;
        if run
            .adapters
            .reader
            .sessions(db.connection())?
            .iter()
            .any(|s| s.session_id == id)
        {
            continue;
        }
        let mut protected = false;
        for table in [
            "session_retention_tombstones",
            "session_message_retention_tombstones",
        ] {
            let exists: bool = db.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
                [table],
                |r| r.get(0),
            )?;
            if exists
                && db.connection().query_row(
                    &format!("SELECT EXISTS(SELECT 1 FROM {table} WHERE session_id=?1)"),
                    [id],
                    |r| r.get::<_, bool>(0),
                )?
            {
                protected = true;
                break;
            }
        }
        if protected {
            continue;
        }
        let Ok(last) = root.stat_at(&name) else {
            continue;
        };
        if last.info.identity == before.info.identity
            && last.info.kind == noko_fsafe::FileKind::Regular
        {
            root.unlink_at(&name)?;
            removed += 1;
        }
        drop(guard);
    }
    Ok(removed)
}

/// Resume up to `limit` pending tombstones. The caller must run this before new admissions.
pub fn resume_pending(
    registry: &SessionExecutionLockRegistry,
    artifact_root: &str,
    memory_root: &str,
    limit: usize,
    cleanup: &impl SecondaryCleanup,
) -> Result<RecoveryReport, RecoveryError> {
    let read = Database::open(
        registry.database(),
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )?;
    let mut statement = read.connection().prepare(
        "SELECT session_id, artifact_root, memory_root FROM session_retention_tombstones WHERE cleanup_pending=1 ORDER BY session_id LIMIT ?1",
    )?;
    let rows = statement
        .query_map([i64::try_from(limit).unwrap_or(i64::MAX)], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    drop(statement);
    drop(read);
    let mut report = RecoveryReport::default();
    for (id, artifact, memory) in rows {
        if artifact != artifact_root || memory != memory_root {
            report.pending_roots_mismatch += 1;
            continue;
        }
        let _guard = match registry.acquire_pending(&id, artifact_root, memory_root) {
            Ok(guard) => guard,
            Err(ExecutionLockError::Contended) => {
                report.execution_locked += 1;
                continue;
            }
            Err(ExecutionLockError::PendingRootsMismatch) => {
                report.pending_roots_mismatch += 1;
                continue;
            }
            Err(error) => return Err(error.into()),
        };
        if !cleanup.cleanup(&id)? {
            report.secondary_ownership_changed += 1;
            continue;
        }
        let mut db = Database::open(
            registry.database(),
            OpenMode::ReadWriteCreate,
            &SqliteOptions::writable_default(),
            CancellationToken::new(),
        )?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let changed = tx.execute(
            "UPDATE session_retention_tombstones SET cleanup_pending=0, payload_bytes=0 WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2 AND memory_root=?3",
            (&id, artifact_root, memory_root),
        )?;
        if changed != 1 {
            return Err(RecoveryError::Changed);
        }
        tx.commit()?;
        report.finalized += 1;
    }
    Ok(report)
}
