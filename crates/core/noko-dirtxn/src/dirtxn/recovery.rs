//! Pure recovery decisions matching the directory transaction model.

/// Durable transaction phase.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TxnPhase {
    Preparing,
    Prepared,
    Committing,
    LiveMoved,
    Published,
    Committed,
    Failed,
    Recovered,
}
impl TxnPhase {
    /// Whether this phase is absorbing.
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Committed | Self::Failed | Self::Recovered)
    }
}
/// Whether a journal phase transition is permitted.
pub const fn validate_transition(from: TxnPhase, to: TxnPhase) -> bool {
    use TxnPhase::*;
    matches!(
        (from, to),
        (Preparing, Prepared | Failed | Recovered)
            | (Prepared, Committing | Failed | Recovered)
            | (Committing, LiveMoved | Recovered)
            | (LiveMoved, Published | Recovered)
            | (Published, Committed)
    )
}
/// Authenticated content classification for a directory.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DirContent {
    Absent,
    Before,
    After,
    Corrupt,
}
/// Marker classification; a sidecar's boolean denotes authenticated ownership.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MarkerState {
    Absent,
    Complete,
    SidecarOnly(bool),
    RecordOnly,
    NonRegular,
}
/// Relevant on-disk transaction state.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DiskState {
    pub live: DirContent,
    pub rollback: DirContent,
    pub staging: DirContent,
    pub stable_marker: MarkerState,
    pub active_marker: MarkerState,
}
/// Recovery action; ambiguous states must not mutate disk.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RecoveryAction {
    NoOp,
    RollbackPreCommit,
    RestoreRollback,
    RollForward,
    CleanupCommitted,
    CleanupFailed,
    CleanupRecovered,
    NoActionAmbiguous,
}
fn marker_ok(terminal: bool, marker: MarkerState) -> bool {
    matches!(marker, MarkerState::Absent | MarkerState::Complete)
        || (terminal && marker == MarkerState::SidecarOnly(true))
}
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    use super::{MarkerState, marker_ok};

    pub fn marker_ok_for_replay(terminal: bool, marker: MarkerState) -> bool {
        marker_ok(terminal, marker)
    }
}
/// Decide recovery without changing the filesystem.
pub fn decide_recovery(phase: TxnPhase, state: DiskState) -> RecoveryAction {
    use DirContent::*;
    use RecoveryAction::*;
    use TxnPhase::*;
    if !marker_ok(phase.is_terminal(), state.stable_marker)
        || !marker_ok(phase.is_terminal(), state.active_marker)
        || (!phase.is_terminal()
            && (state.stable_marker != MarkerState::Complete
                || state.active_marker != MarkerState::Complete))
    {
        return NoActionAmbiguous;
    }
    let markers_absent =
        state.stable_marker == MarkerState::Absent && state.active_marker == MarkerState::Absent;
    match (phase, state.live, state.rollback, state.staging) {
        (Preparing | Prepared | Committing, Before, Absent, After) => RollbackPreCommit,
        (Committing | LiveMoved, Absent, Before, After) => RestoreRollback,
        (LiveMoved | Published, After, Before, Absent) => RollForward,
        (Committed, After, Absent, Absent) if markers_absent => NoOp,
        (Committed, After, Absent | Before, Absent) => CleanupCommitted,
        (Failed, Before, Absent, Absent) if markers_absent => NoOp,
        (Failed, Before, Absent, Absent | After) => CleanupFailed,
        (Recovered, Before, Absent, Absent) if markers_absent => NoOp,
        (Recovered, Before, Absent, Absent) => CleanupRecovered,
        _ => NoActionAmbiguous,
    }
}
/// Decide whether a detached snapshot can safely recover.
pub fn decide_detached_recovery(
    phase: TxnPhase,
    stored: Option<&str>,
    expected: &str,
    actual: &str,
) -> RecoveryAction {
    if stored != Some(expected) || expected != actual {
        return RecoveryAction::NoActionAmbiguous;
    }
    match phase {
        TxnPhase::Published => RecoveryAction::RollForward,
        TxnPhase::Preparing | TxnPhase::Prepared | TxnPhase::Committing | TxnPhase::LiveMoved => {
            RecoveryAction::RollbackPreCommit
        }
        _ => RecoveryAction::NoActionAmbiguous,
    }
}
/// Mutable registry operation phase.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MutablePhase {
    Prepared,
    MovingOriginal,
    OriginalBackedUp,
    PublishingReplacement,
    ReplacementPublished,
}
/// Consolidation operation phase.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ConsolidationPhase {
    Prepared,
    ReplacementPublished,
    RetiringSources,
    Committed,
}
/// Safe registry recovery action.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RegistryRecovery {
    Discard,
    Restore,
    Finish,
    Ambiguous,
}
/// Decide recovery for a mutable replacement.
pub fn decide_mutable_recovery(
    p: MutablePhase,
    digest_matches: bool,
    had_original: bool,
    destination: bool,
    backup: bool,
    replacement: bool,
) -> RegistryRecovery {
    use RegistryRecovery::*;
    if !digest_matches {
        Ambiguous
    } else if replacement {
        if destination { Finish } else { Ambiguous }
    } else if backup {
        if destination { Ambiguous } else { Restore }
    } else if had_original {
        if destination && matches!(p, MutablePhase::Prepared | MutablePhase::MovingOriginal) {
            Discard
        } else {
            Ambiguous
        }
    } else if destination {
        Ambiguous
    } else {
        Discard
    }
}
/// Decide recovery for a mutable deletion.
pub fn decide_mutable_deletion_recovery(
    p: MutablePhase,
    digest_matches: bool,
    original: bool,
    backup: bool,
    activation_removed: bool,
) -> RegistryRecovery {
    use RegistryRecovery::*;
    if !digest_matches {
        return Ambiguous;
    }
    match (p, original, backup, activation_removed) {
        (MutablePhase::ReplacementPublished, false, _, true) => Finish,
        (MutablePhase::ReplacementPublished, false, true, false) => Restore,
        (MutablePhase::ReplacementPublished, true, false, false) => Discard,
        (MutablePhase::ReplacementPublished, _, _, _) => Ambiguous,
        (_, false, true, _) => Restore,
        (MutablePhase::Prepared | MutablePhase::MovingOriginal, true, false, _) => Discard,
        _ => Ambiguous,
    }
}
/// Decide recovery for consolidation.
pub fn decide_consolidation_recovery(
    p: ConsolidationPhase,
    digest_matches: bool,
    replacement: bool,
    backups: bool,
) -> RegistryRecovery {
    use RegistryRecovery::*;
    if !digest_matches {
        Ambiguous
    } else if p == ConsolidationPhase::Prepared && !replacement {
        Discard
    } else if replacement {
        Finish
    } else if backups {
        Restore
    } else {
        Ambiguous
    }
}

/// The model fields needed to validate a journal generation chain.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct GenerationRecord {
    pub sequence: u64,
    pub phase: TxnPhase,
    pub verification: Option<String>,
    pub diagnostics: Vec<String>,
}

/// Validate the ordered model fields of a complete generation chain.
pub fn valid_generation_chain(records: &[GenerationRecord]) -> bool {
    let Some(first) = records.first() else {
        return false;
    };
    if first.sequence != 1 || first.phase != TxnPhase::Preparing || first.verification.is_some() {
        return false;
    }
    records.windows(2).all(|pair| {
        let [prev, next] = pair else {
            return false;
        };
        prev.sequence.checked_add(1) == Some(next.sequence)
            && validate_transition(prev.phase, next.phase)
            && (next.verification == prev.verification
                || (prev.phase == TxnPhase::Preparing
                    && prev.verification.is_none()
                    && next.verification.is_some()))
            && next.diagnostics.starts_with(&prev.diagnostics)
    })
}
