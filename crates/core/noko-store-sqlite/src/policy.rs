//! Pure admission and write decisions corresponding to the session-store model.
use chrono::{DateTime, Utc};
use noko_session::{
    model::{FailureKind, SessionStatus},
    store::StoreError,
};

/// Current runtime schema generation.
pub const CURRENT_GENERATION: u32 = 15;
/// Generations for which a migration step exists.
pub const REGISTERED_SOURCES: &[u32] = &[2, 3, 9, 10, 11, 12, 13, 14];

/// Whether every step from the stamped generation to the target exists.
#[must_use]
pub fn has_complete_path(stamped: u32, target: u32, sources: &[u32]) -> bool {
    stamped == target || (stamped < target && (stamped..target).all(|n| sources.contains(&n)))
}

/// Facts established by non-mutating schema inspection.
#[derive(Debug, Clone, Copy)]
pub struct SchemaProbe {
    pub writable: bool,
    pub stamped: u32,
    pub has_definition_heads: bool,
    pub has_qualifying_legacy_table: bool,
}
/// Determine whether a legacy database is eligible for the separate discard path.
#[must_use]
pub fn decide_discard(probe: &SchemaProbe) -> bool {
    probe.writable
        && probe.stamped < CURRENT_GENERATION
        && !has_complete_path(probe.stamped, CURRENT_GENERATION, REGISTERED_SOURCES)
        && !probe.has_definition_heads
        && probe.has_qualifying_legacy_table
}
/// Snapshot fields relevant to the terminal write guard.
#[derive(Debug, Clone)]
pub struct SnapshotMeta {
    pub status: SessionStatus,
    pub failure_kind: Option<FailureKind>,
    pub updated_at: DateTime<Utc>,
}
/// Inputs to the terminal write guard.
#[derive(Debug, Clone)]
pub struct TerminalWriteInput {
    pub has_attempt: bool,
    pub stored: Option<SnapshotMeta>,
    pub incoming: SnapshotMeta,
    pub pending_cancel: bool,
    pub pending_handover: bool,
    pub is_cancellation: bool,
}
/// Enforce cancellation settlement and immutable terminal snapshots.
pub fn decide_terminal_write(input: &TerminalWriteInput) -> Result<(), StoreError> {
    if !input.has_attempt {
        return Ok(());
    }
    if let Some(stored) = &input.stored
        && stored.status.is_terminal()
    {
        return if input.incoming.status.is_terminal()
            && input.incoming.status == stored.status
            && input.incoming.failure_kind == stored.failure_kind
            && input.incoming.updated_at >= stored.updated_at
        {
            Ok(())
        } else {
            Err(StoreError::TerminalSnapshotConflict)
        };
    }
    if input.incoming.status.is_terminal()
        && (input.pending_cancel || input.pending_handover)
        && !(input.is_cancellation
            || (input.pending_handover
                && input.incoming.status == SessionStatus::Failed
                && input.incoming.failure_kind == Some(FailureKind::Stalled)))
    {
        return Err(StoreError::CancellationPending);
    }
    Ok(())
}
/// Family deletion vetoes established inside the caller transaction.
#[derive(Debug, Clone, Copy, Default)]
pub struct FamilyDeletionInput {
    pub running: bool,
    pub pinned: bool,
    pub externally_referenced: bool,
}
/// Refuse deletion of a family that is running, pinned, or referenced externally.
pub fn decide_family_deletion(input: &FamilyDeletionInput) -> Result<(), StoreError> {
    let reason = if input.running {
        Some("running")
    } else if input.pinned {
        Some("pinned")
    } else if input.externally_referenced {
        Some("externally referenced")
    } else {
        None
    };
    match reason {
        Some(reason) => Err(StoreError::FamilyDeletionBlocked {
            reason: reason.to_owned(),
        }),
        None => Ok(()),
    }
}
/// Result of a verified destructive cleanup.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscardOutcome {
    NoOp,
    Discarded,
}
/// Attestation of OS-enforced exclusion of independent directory writers.
/// The ordinary CLI cannot construct this authority from mode bits or advisory locks.
#[derive(Debug)]
pub struct ExclusiveRootAuthority {
    _private: (),
}
