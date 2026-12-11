//! Transactional admission and deletion of one terminal session family.
use crate::{
    exec_lock::{ExecutionLockError, SessionExecutionLockRegistry},
    executor::{RecoveryError, SecondaryCleanup},
    family::{ByteKind, Family, FamilyPolicy, SessionMetadata, plan_families},
    triggers::ensure_session_retention_triggers,
};
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use rusqlite::{Connection, TransactionBehavior};
use std::collections::BTreeSet;
use tokio_util::sync::CancellationToken;

/// Reads all metadata and protection state using the admission transaction.
pub trait TaskStateReader {
    fn sessions(&self, conn: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError>;
}
/// Removes bot runtime rows in the same transaction as session deletion.
pub trait BotRuntimeRowDeleter {
    fn delete_runtime_rows(
        &self,
        conn: &Connection,
        family: &Family,
    ) -> Result<(), FamilyExecutionError>;
}
/// Removes session payloads in the same transaction as tombstones.
pub trait SessionFamilyDeleter {
    fn delete_family_tx(
        &self,
        conn: &Connection,
        family: &Family,
    ) -> Result<(), FamilyExecutionError>;
    /// Remove results without deleting independently retained messages.
    fn delete_family_preserving_messages_tx(
        &self,
        _conn: &Connection,
        _family: &Family,
    ) -> Result<(), FamilyExecutionError> {
        Err(FamilyExecutionError::IndependentMessagesUnsupported)
    }
}
/// Crash injection boundaries.
#[derive(Clone, Copy)]
pub enum RetentionFaultPoint {
    BeforeTransaction,
    BeforeSecondaryCleanup,
    BeforeFinalCompaction,
}
/// Injected fault callback; returning an error interrupts execution.
pub trait RetentionFaultHook {
    fn check(&self, point: RetentionFaultPoint) -> Result<(), FamilyExecutionError>;
}
/// Admission or deletion failure.
#[derive(Debug, thiserror::Error)]
pub enum FamilyExecutionError {
    #[error(transparent)]
    Lock(#[from] ExecutionLockError),
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Recovery(#[from] RecoveryError),
    #[error("foreign database")]
    ForeignDatabase,
    #[error("pending cleanup must be resumed before admission")]
    PendingCleanup,
    #[error("family changed during admission")]
    ChangedDuringAdmission,
    #[error("results adapter cannot preserve independently retained messages")]
    IndependentMessagesUnsupported,
    #[error("retention fault injected")]
    Fault,
    #[error("payload byte count is invalid")]
    InvalidBytes,
}

/// Consumer adapters for transactional family admission.
pub struct FamilyAdapters<'a> {
    pub reader: &'a dyn TaskStateReader,
    pub bot_deleter: &'a dyn BotRuntimeRowDeleter,
    pub family_deleter: &'a dyn SessionFamilyDeleter,
    pub fault: &'a dyn RetentionFaultHook,
}

/// Roots and timestamp recorded with newly admitted tombstones.
pub struct FamilyContext<'a> {
    pub artifact_root: &'a str,
    pub memory_root: &'a str,
    pub pruned_at: &'a str,
}

/// Delete one planned results family, keeping locks through secondary cleanup.
pub fn execute_family(
    registry: &SessionExecutionLockRegistry,
    expected: &Family,
    policy: &FamilyPolicy,
    now: i64,
    context: &FamilyContext<'_>,
    adapters: &FamilyAdapters<'_>,
    cleanup: &impl SecondaryCleanup,
) -> Result<(), FamilyExecutionError> {
    execute_family_mode(
        registry, expected, policy, now, context, adapters, cleanup, false,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn execute_family_mode(
    registry: &SessionExecutionLockRegistry,
    expected: &Family,
    policy: &FamilyPolicy,
    now: i64,
    context: &FamilyContext<'_>,
    adapters: &FamilyAdapters<'_>,
    cleanup: &impl SecondaryCleanup,
    preserve_messages: bool,
) -> Result<(), FamilyExecutionError> {
    if matches!(policy.byte_kind, ByteKind::Messages) {
        return crate::executor_messages::execute_message_family(
            registry, expected, policy, now, context, adapters,
        );
    }
    let mut ids: Vec<_> = expected
        .members
        .iter()
        .map(|m| m.session_id.as_str())
        .collect();
    ids.sort_unstable();
    let mut guards = Vec::with_capacity(ids.len());
    for id in &ids {
        guards.push(registry.acquire(id, true)?);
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
    let recognized: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name IN ('workflow_runtime_snapshots','cli_workflow_sessions'))", [], |r| r.get(0))?;
    if !recognized {
        return Err(FamilyExecutionError::ForeignDatabase);
    }
    ensure_session_retention_triggers(&tx)?;
    let fresh = plan_families(adapters.reader.sessions(&tx)?, policy, now)
        .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
    let selected = fresh
        .selected
        .iter()
        .find(|f| f.root_id == expected.root_id)
        .ok_or(FamilyExecutionError::ChangedDuringAdmission)?;
    let actual_ids: BTreeSet<_> = selected
        .members
        .iter()
        .map(|m| m.session_id.as_str())
        .collect();
    if actual_ids != ids.iter().copied().collect() {
        return Err(FamilyExecutionError::ChangedDuringAdmission);
    }
    for member in &selected.members {
        let bytes =
            i64::try_from(member.result_bytes).map_err(|_| FamilyExecutionError::InvalidBytes)?;
        tx.execute("INSERT INTO session_retention_tombstones(session_id,workflow_id,root_id,pruned_at,artifact_root,memory_root,payload_bytes,cleanup_pending) VALUES (?1,?2,?3,?4,?5,?6,?7,1)", (&member.session_id, &member.workflow_id, &selected.root_id, context.pruned_at, context.artifact_root, context.memory_root, bytes))?;
    }
    adapters.bot_deleter.delete_runtime_rows(&tx, selected)?;
    if preserve_messages {
        adapters
            .family_deleter
            .delete_family_preserving_messages_tx(&tx, selected)?;
    } else {
        adapters.family_deleter.delete_family_tx(&tx, selected)?;
    }
    tx.commit()?;
    adapters
        .fault
        .check(RetentionFaultPoint::BeforeSecondaryCleanup)?;
    for id in &ids {
        if cleanup.cleanup(id)? {
            let changed = db.connection().execute("UPDATE session_retention_tombstones SET cleanup_pending=0,payload_bytes=0 WHERE session_id=?1 AND cleanup_pending=1 AND artifact_root=?2 AND memory_root=?3", (id, context.artifact_root, context.memory_root))?;
            if changed != 1 {
                return Err(FamilyExecutionError::ChangedDuringAdmission);
            }
        }
    }
    drop(guards);
    Ok(())
}
