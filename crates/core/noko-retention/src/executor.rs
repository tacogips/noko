//! Recovery of interrupted secondary cleanup.
use crate::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor_family::{
        FamilyAdapters, FamilyContext, FamilyExecutionError, RetentionFaultPoint,
        execute_family_mode,
    },
    family::{ByteKind, Family, FamilyPolicy, TerminalRetentionPlan, plan_families},
    report::{OrphanLockReport, ProtectedFamily},
};
use noko_sqlitex::turso::TransactionBehavior;
use noko_sqlitex::turso::params;
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
use tokio_util::sync::CancellationToken;

/// Secondary cleanup must be idempotent and use descriptor-pinned roots.
pub trait SecondaryCleanup {
    /// Return false if ownership changed and cleanup must remain pending.
    fn cleanup(&self, session_id: &str) -> Result<bool, RecoveryError>;

    /// Whether `cleanup` returned false because it keeps the entry on purpose.
    /// Such a cleanup stays pending without counting against the work limit.
    fn retained(&self, _session_id: &str) -> bool {
        false
    }
}

/// Summary of attempted pending tombstones.
#[derive(Debug, Default)]
pub struct RecoveryReport {
    pub finalized: usize,
    pub pending_roots_mismatch: usize,
    pub execution_locked: usize,
    pub secondary_ownership_changed: usize,
    /// Cleanups left pending because the entry is kept on purpose.
    pub retained: usize,
}

/// Pending cleanup failed without clearing its tombstone.
#[derive(Debug, thiserror::Error)]
pub enum RecoveryError {
    #[error(transparent)]
    Lock(#[from] ExecutionLockError),
    #[error(transparent)]
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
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
    pub selected_families: usize,
    /// Sessions of the selected results families.
    pub selected_session_ids: Vec<String>,
    pub protected_families: usize,
    pub execution_locked: usize,
    pub changed_during_admission: usize,
    pub pending_roots_mismatch: usize,
    pub secondary_ownership_changed: usize,
    pub orphan_locks_removed: usize,
    /// Orphan locks found; a preview selects without removing.
    pub orphan_locks_selected: usize,
    pub orphan_locks_busy: usize,
    /// Bytes of this category held by the selected families.
    pub selected_bytes: u64,
    /// Bytes of this category held by the removed families.
    pub removed_bytes: u64,
    /// Message bytes removed together with results families.
    pub followed_message_bytes: u64,
    /// Removed message sets whose session results were already retired.
    pub orphan_sessions: usize,
    /// Families kept, by plan protection or by admission.
    pub protected: Vec<ProtectedFamily>,
    pub work_limit_reached: bool,
    /// True when no byte cap is configured or the remaining bytes fit the cap.
    pub cap_achieved: bool,
    /// Durable `session_retention_scrub_state.pending == 1` remains uncleared:
    /// deleted payload bytes may still be physically present on disk.
    pub physical_scrub_pending: bool,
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
    Sqlite(#[from] noko_sqlitex::turso::SqlitexError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Fs(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Scrub(#[from] crate::scrub::ScrubError),
    #[error("foreign database")]
    ForeignDatabase,
    #[error("invalid retention policy or metadata")]
    InvalidPolicyOrMetadata,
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
    let recognized: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name IN ('workflow_runtime_snapshots','cli_workflow_sessions'))", [], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
    if !recognized {
        return Err(RetentionExecutionError::ForeignDatabase);
    }
    let has_tombstones: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_retention_tombstones')", [], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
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

/// Describe the families a plan keeps.
pub(crate) fn protected_families(families: &[Family]) -> Vec<ProtectedFamily> {
    families
        .iter()
        .filter_map(|family| {
            family.protection.as_ref().map(|reason| ProtectedFamily {
                root_id: family.root_id.clone(),
                reason: reason.code().into(),
            })
        })
        .collect()
}

impl RetentionReport {
    pub(crate) fn keep(&mut self, family: &Family, reason: &str) {
        self.protected.push(ProtectedFamily {
            root_id: family.root_id.clone(),
            reason: reason.into(),
        });
    }
}

/// Preview or execute bounded results retention, resuming prior cleanup first.
pub fn run_retention(
    run: &RetentionRun<'_>,
    cleanup: &impl SecondaryCleanup,
) -> Result<RetentionReport, RetentionExecutionError> {
    run_retention_mode(run, cleanup, false)
}

/// Run results retention while requiring the adapter to preserve independent messages.
pub fn run_retention_preserving_messages(
    run: &RetentionRun<'_>,
    cleanup: &impl SecondaryCleanup,
) -> Result<RetentionReport, RetentionExecutionError> {
    run_retention_mode(run, cleanup, true)
}

fn run_retention_mode(
    run: &RetentionRun<'_>,
    cleanup: &impl SecondaryCleanup,
    preserve_messages: bool,
) -> Result<RetentionReport, RetentionExecutionError> {
    if matches!(run.policy.byte_kind, ByteKind::Messages) {
        return crate::executor_messages::run_messages(run);
    }
    let Some((initial, pending)) = read_plan(run)? else {
        return Ok(RetentionReport::default());
    };
    let mut report = RetentionReport {
        before_bytes: initial.before_bytes,
        remaining_bytes: initial.remaining_bytes,
        pending_cleanup_count: pending,
        work_limit_reached: initial.work_limit_reached,
        selected_families: initial.selected.len(),
        selected_session_ids: initial
            .selected
            .iter()
            .flat_map(|family| &family.members)
            .map(|member| member.session_id.clone())
            .collect(),
        protected_families: initial.protected.len(),
        selected_bytes: initial.selected.iter().map(|family| family.bytes).sum(),
        protected: protected_families(&initial.protected),
        ..RetentionReport::default()
    };
    if run.dry_run {
        report.cap_achieved = run
            .policy
            .max_bytes
            .is_none_or(|cap| report.remaining_bytes <= cap)
            && pending == 0;
        report.physical_scrub_pending = crate::scrub::read_pending(run.registry.database())?;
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
        match execute_family_mode(
            run.registry,
            family,
            run.policy,
            run.now,
            run.context,
            run.adapters,
            cleanup,
            preserve_messages,
        ) {
            Ok(()) => {
                report.deleted_families += 1;
                report.removed_bytes = report.removed_bytes.saturating_add(family.bytes);
                if !preserve_messages {
                    report.followed_message_bytes = family
                        .members
                        .iter()
                        .fold(report.followed_message_bytes, |total, member| {
                            total.saturating_add(member.message_bytes)
                        });
                }
            }
            Err(FamilyExecutionError::Lock(ExecutionLockError::Contended)) => {
                report.execution_locked += 1;
                report.keep(family, "executionLocked");
            }
            Err(FamilyExecutionError::ChangedDuringAdmission) => {
                report.changed_during_admission += 1;
                report.keep(family, "changedDuringAdmission");
            }
            Err(error) => return Err(error.into()),
        }
    }
    report.work_limit_reached |= current.selected.len() > budget;
    let orphans = sweep_orphan_locks(run, ORPHAN_LOCK_LIMIT)?;
    report.orphan_locks_selected = usize::try_from(orphans.selected_count).unwrap_or(usize::MAX);
    report.orphan_locks_removed = usize::try_from(orphans.removed_count).unwrap_or(usize::MAX);
    report.orphan_locks_busy = usize::try_from(orphans.skipped_busy).unwrap_or(usize::MAX);
    run.adapters
        .fault
        .check(RetentionFaultPoint::BeforeFinalCompaction)?;
    report.physical_scrub_pending = crate::scrub::finalize_physical_scrub(
        run.registry.database(),
        report.deleted_families > 0,
    )?;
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

const ORPHAN_LOCK_LIMIT: usize = 1000;

/// Whether a session or a retention tombstone still owns the lock for `id`.
fn lock_is_owned(run: &RetentionRun<'_>, id: &str) -> Result<bool, RetentionExecutionError> {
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
        return Ok(true);
    }
    for table in [
        "session_retention_tombstones",
        "session_message_retention_tombstones",
    ] {
        let exists: bool = db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
            params![table],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )?;
        if exists
            && db.connection().query_row(
                &format!("SELECT EXISTS(SELECT 1 FROM {table} WHERE session_id=?1)"),
                params![id],
                |r| r.get::<_, i64>(0).map(|v| v != 0),
            )?
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn lock_names(
    run: &RetentionRun<'_>,
    limit: usize,
) -> Result<Vec<String>, RetentionExecutionError> {
    Ok(run
        .registry
        .locks_root()
        .names_at("")?
        .into_iter()
        .take(limit)
        .filter(|name| name.strip_suffix(".lock").is_some_and(|id| !id.is_empty()))
        .collect())
}

/// Count orphan locks without acquiring or removing any of them. The registry
/// must be rooted at the lock directory, not at the session store.
pub fn preview_orphan_locks(
    run: &RetentionRun<'_>,
) -> Result<OrphanLockReport, RetentionExecutionError> {
    let mut report = OrphanLockReport::default();
    if !run.registry.database().try_exists()? {
        return Ok(report);
    }
    let root = run.registry.locks_root();
    for name in lock_names(run, ORPHAN_LOCK_LIMIT)? {
        let id = name.strip_suffix(".lock").unwrap_or_default();
        // As in the sweep, only a regular file can be an orphan lock.
        if !root
            .stat_at(&name)
            .is_ok_and(|stat| stat.info.kind == noko_fsafe::FileKind::Regular)
        {
            continue;
        }
        if !lock_is_owned(run, id)? {
            report.selected_count += 1;
        }
    }
    Ok(report)
}

fn sweep_orphan_locks(
    run: &RetentionRun<'_>,
    limit: usize,
) -> Result<OrphanLockReport, RetentionExecutionError> {
    let root = run.registry.locks_root();
    let mut report = OrphanLockReport::default();
    for name in lock_names(run, limit)? {
        let id = name.strip_suffix(".lock").unwrap_or_default();
        let Ok(before) = root.stat_at(&name) else {
            continue;
        };
        if before.info.kind != noko_fsafe::FileKind::Regular {
            continue;
        }
        let guard = match run.registry.acquire_file(id) {
            Ok(guard) => guard,
            Err(ExecutionLockError::Contended) => {
                report.skipped_busy += 1;
                continue;
            }
            Err(ExecutionLockError::InvalidSession | ExecutionLockError::IdentityChanged) => {
                continue;
            }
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
        if lock_is_owned(run, id)? {
            continue;
        }
        let Ok(last) = root.stat_at(&name) else {
            continue;
        };
        if last.info.identity == before.info.identity
            && last.info.kind == noko_fsafe::FileKind::Regular
        {
            report.selected_count += 1;
            root.unlink_at(&name)?;
            report.removed_count += 1;
        }
        drop(guard);
    }
    Ok(report)
}

/// Resume up to `limit` pending tombstones. The caller must run this before new admissions.
/// Tombstones of other roots and kept entries can stay pending indefinitely, so
/// they do not count against `limit`.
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
        "SELECT session_id, artifact_root, memory_root FROM session_retention_tombstones WHERE cleanup_pending=1 ORDER BY session_id",
    )?;
    let rows = statement
        .query_map([], |row| {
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
        if report.finalized + report.execution_locked + report.secondary_ownership_changed >= limit
        {
            break;
        }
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
            if cleanup.retained(&id) {
                report.retained += 1;
            } else {
                report.secondary_ownership_changed += 1;
            }
            continue;
        }
        let mut db = noko_store_sqlite::schema::open_live_writable(registry.database())?;
        let tx = db
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let changed = tx.execute(
            "UPDATE session_retention_tombstones SET cleanup_pending=0, payload_bytes=0 WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2 AND memory_root=?3",
            noko_sqlitex::turso::params![id, artifact_root, memory_root],
        )?;
        if changed != 1 {
            return Err(RecoveryError::Changed);
        }
        tx.commit()?;
        report.finalized += 1;
    }
    Ok(report)
}
