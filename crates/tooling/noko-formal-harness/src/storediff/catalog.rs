//! Single dispatch point and inventory for store differential implementations.
use std::path::Path;

#[derive(Clone, Copy, Debug)]
pub struct Store {
    pub name: &'static str,
    pub ops: &'static [&'static str],
    pub implemented: bool,
    pub divergences: &'static [(&'static str, &'static str)],
}

/// Observed Rust/Lean model disagreements that require closeout decisions.
pub const WORK_DIVERGENCES: &[(&str, &str)] = &[
    (
        "orphan_task_ignored",
        "Rust fences by session and ignores the supplied task; Lean checks task admission",
    ),
    (
        "orphan_missing_backend",
        "Rust reports a backend failure when no live leased attempt exists; Lean reports missing",
    ),
    (
        "orphan_inactive_backend",
        "Rust reports a backend failure when no live leased attempt exists; Lean reports invalid for an inactive attempt or lease",
    ),
    (
        "reconcile_sealed_receipt_conflict",
        "Rust rejects a repeated report whose fingerprint differs from its sealed receipt; Lean accepts reconciliation of an existing attempt",
    ),
    (
        "reserve_waiting_task",
        "Rust rejects reservation of a task waiting on a handover; Lean permits reservation when the task is nonterminal and has no live attempt",
    ),
    (
        "cancelled_prestart_report",
        "Rust checks report authorization before pending cancellation; Lean checks cancellation first",
    ),
    (
        "takeover_starts_successor",
        "Rust creates and authorizes the successor and lease during takeover; Lean only consumes the handover",
    ),
    (
        "human_decision_admission",
        "Rust requires a task awaiting a human decision; Lean admits it on an active task",
    ),
    (
        "authorized_handover_missing",
        "Rust checks handover admission while Lean first reports the handover missing",
    ),
    (
        "seal_new_handover",
        "Rust creates a sealed handover from an authorized report; Lean requires an existing handover",
    ),
    (
        "reserve_ready_task",
        "Rust starts a ready task and creates its lease; Lean only records a reserved attempt",
    ),
    (
        "repeated_recovery_token",
        "Rust rotates the launch token on recovery and rejects stale repeats; Lean recovery is idempotent",
    ),
    (
        "authorization_after_recovery",
        "Rust recovery rotates the launch token and rejects the adapter's stale authorization token; Lean recovery preserves authorization eligibility",
    ),
    (
        "uncredentialed_prestart_report",
        "Rust requires report authorization before reconciliation; Lean reconciles any existing attempt",
    ),
    (
        "system_decision_missing_task",
        "The adapter only supports human decision transactions and rejects system producers before calling Rust; Lean first reports a missing task",
    ),
    (
        "authorize_missing_attempt",
        "Rust reports an invalid launch token for a missing attempt; Lean reports missing",
    ),
    (
        "recover_missing_attempt",
        "Rust reports an invalid launch token for a missing attempt; Lean reports missing",
    ),
    (
        "handover_requires_report_lease",
        "Rust stages handover through an authorized report lease; Lean first checks for an unsealed handover",
    ),
    (
        "system_decision_requires_human_admission",
        "The adapter only supports human decision transactions and rejects system producers before calling Rust; Lean admits system decisions directly",
    ),
    (
        "cancellation_missing_attempt",
        "Rust requires an existing attempt for cancellation; Lean accepts a cancellation for any id",
    ),
    (
        "repeated_cancellation",
        "Rust returns cancelled for a repeated pending request; Lean accepts it",
    ),
    (
        "authorized_workflow_prestart_report",
        "Rust reconciles a workflow task's authorized pre-start report through the full terminal path (task succeeded, attempt terminal, lease released); Lean only marks the attempt reconciled",
    ),
    (
        "seal_unknown_task_invalid",
        "Rust rejects sealing for a task that does not own the attempt as invalid input; Lean reports the missing task",
    ),
    (
        "authorized_prestart_report",
        "Rust rejects a report before node start as conflict; Lean accepts any existing attempt",
    ),
];

pub const STORES: &[Store] = &[
    Store {
        name: "work",
        ops: &[
            "work.request",
            "work.authorize_launch",
            "work.recover_pre_launch",
            "work.reconcile",
            "work.cancel",
            "work.fence_orphan",
            "work.seal_handover",
            "work.apply_decision",
            "work.reserve_takeover",
        ],
        implemented: true,
        divergences: WORK_DIVERGENCES,
    },
    Store {
        name: "session",
        ops: &[
            "Core.SessionStore.releasePayloads",
            "Core.SessionStore.sweepStep",
            "Core.SessionStore.isReferenced",
            "Core.SessionStore.releaseFuel",
            "Core.SessionStore.deleteFamily",
            "Core.SessionStore.eraseFamily",
            "Core.SessionStore.decideFamilyDeletion",
            "Core.SessionStore.admitsGitRecovery",
            "Core.SessionStore.decideGitRecovery",
        ],
        implemented: true,
        divergences: super::session::SESSION_DIVERGENCES,
    },
    Store {
        name: "specialist",
        ops: &[
            "Core.SpecialistStore.advanceLaunchPhase",
            "Core.SpecialistStore.assignTask",
            "Core.SpecialistStore.canAutoRetry",
            "Core.SpecialistStore.canRelaunch",
            "Core.SpecialistStore.completeDelivery",
            "Core.SpecialistStore.fenceStaleDelivering",
            "Core.SpecialistStore.mutateTask",
            "Core.SpecialistStore.ownerActiveCount",
            "Core.SpecialistStore.releaseLease",
            "Core.SpecialistStore.renewLease",
            "Core.SpecialistStore.selectHeadOfLine",
            "Core.SpecialistStore.takeoverLease",
        ],
        implemented: true,
        divergences: super::specialist::SPECIALIST_DIVERGENCES,
    },
];

pub fn generate(root: &Path, oracle: &Path, store: &str) -> Result<(), String> {
    match store {
        "work" => super::work::generate(root, oracle),
        "session" => super::session::generate(root, oracle),
        "specialist" => super::specialist::generate(root, oracle),
        _ => Err(format!("unknown storediff store {store}")),
    }
}

/// Return every exemption whose referenced operation is not yet implemented.
pub fn pending_references() -> Vec<&'static str> {
    use crate::adapter::{AdapterKind, Exemption};
    let mut pending: Vec<_> = crate::adapters::entries()
        .into_iter()
        .filter_map(|entry| {
            if let AdapterKind::Exempt(Exemption::CoveredByStorediff { op }) = entry.kind {
                (!STORES
                    .iter()
                    .any(|store| store.implemented && store.ops.contains(&op)))
                .then_some(op)
            } else {
                None
            }
        })
        .collect();
    pending.sort_unstable();
    pending.dedup();
    pending
}

#[cfg(test)]
mod tests {
    #[test]
    fn work_catalog_ids_cover_operation_variants() {
        use super::super::work::Op;
        let ops = [
            Op::ReserveAttempt {
                task_id: 1,
                attempt_id: 2,
            },
            Op::AuthorizeLaunch { id: 2 },
            Op::RecoverPreLaunch { id: 2 },
            Op::ReconcileAttempt { id: 2 },
            Op::RequestCancellation { id: 2 },
            Op::FenceOrphan {
                task_id: 1,
                attempt_id: 2,
            },
            Op::SealHandover {
                task_id: 1,
                attempt_id: 2,
                handover_id: 3,
            },
            Op::ApplyDecision {
                id: 3,
                decision: serde_json::Value::Null,
            },
            Op::GrantTakeover {
                id: 3,
                successor: 4,
            },
        ];
        let ids: std::collections::BTreeSet<_> = ops.iter().map(Op::catalog_id).collect();
        let work = super::STORES
            .iter()
            .find(|store| store.name == "work")
            .unwrap();
        assert_eq!(ids, work.ops.iter().copied().collect());
        assert!(work.implemented);
    }

    #[test]
    fn storediff_references_are_implemented() {
        let pending = super::pending_references();
        assert!(
            pending.is_empty(),
            "unimplemented storediff operations: {pending:?}"
        );
    }
}
