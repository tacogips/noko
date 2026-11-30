//! Consolidation requests and fail-closed recovery decisions.

use crate::{activation::ActivationRecord, catalog::WorkflowQuery};
use std::path::Path;

/// Publish a replacement and deactivate the selected workflow origins.
pub struct DeactivateConsolidation<'a> {
    pub sources: &'a [WorkflowQuery],
    pub replacement_id: &'a str,
    pub replacement: &'a Path,
    pub replacement_activation: Option<ActivationRecord>,
    pub source_deactivation: ActivationRecord,
}

/// Publish a replacement and remove the selected mutable workflows.
pub struct DeleteConsolidation<'a> {
    pub sources: &'a [WorkflowQuery],
    pub replacement_id: &'a str,
    pub replacement: &'a Path,
    pub replacement_activation: Option<ActivationRecord>,
}

/// Durable interruption boundaries of Delete consolidation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeleteConsolidationEvent {
    Phase(ConsolidationPhase),
    SourceBackedUp(String),
    SourceRestored(String),
    BackupCleanupPrepared,
    BackupRetired(String),
}

/// Persisted phase of a consolidation transaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum ConsolidationPhase {
    Prepared,
    ReplacementPublished,
    RetiringSources,
    Committed,
}

/// Verified state of the replacement tree compared with the journal digest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReplacementState {
    Missing,
    DigestMatches,
    DigestMismatch,
    Unreadable,
}

/// Whether the complete rollback inputs were verified against their journal records.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RollbackEvidence {
    Verified,
    MissingOrInvalid,
}

/// Recovery action. `FailClosed` must not mutate any transaction artifacts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConsolidationRecovery {
    DiscardPrepared,
    RollBack,
    FinishRetiringSources,
    FailClosed,
}

/// Decide recovery only from verified replacement and rollback evidence.
///
/// `Verified` requires every expected backup digest and activation record to be
/// checked by the caller. Missing or unreadable evidence must never be promoted
/// to verified.
#[must_use]
pub fn decide_consolidation_recovery(
    phase: ConsolidationPhase,
    replacement: ReplacementState,
    rollback: RollbackEvidence,
) -> ConsolidationRecovery {
    match (phase, replacement, rollback) {
        (_, ReplacementState::DigestMismatch | ReplacementState::Unreadable, _) => {
            ConsolidationRecovery::FailClosed
        }
        (ConsolidationPhase::Prepared, ReplacementState::Missing, _) => {
            ConsolidationRecovery::DiscardPrepared
        }
        (_, ReplacementState::DigestMatches, _) => ConsolidationRecovery::FinishRetiringSources,
        (_, ReplacementState::Missing, RollbackEvidence::Verified) => {
            ConsolidationRecovery::RollBack
        }
        (_, ReplacementState::Missing, RollbackEvidence::MissingOrInvalid) => {
            ConsolidationRecovery::FailClosed
        }
    }
}
