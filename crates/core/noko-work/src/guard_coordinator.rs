//! Guard orchestration over an injected durable operation boundary.
use crate::{
    decide::guard::{
        GuardPolicy as EvaluationPolicy, GuardSnapshot, GuardViolation, evaluate_guards,
    },
    enums::ViolationAction,
    error::WorkError,
    ids::EvidenceId,
    task::GuardPolicy,
    workspace::WorkspaceFuture,
};

/// Persistence and decision operations required to act on a guard violation.
pub trait GuardOperations: Send + Sync {
    fn save_immutable_guard_evidence<'a>(
        &'a self,
        violation: &'a GuardViolation,
    ) -> WorkspaceFuture<'a, EvidenceId>;
    fn warn<'a>(&'a self, evidence: &'a EvidenceId) -> WorkspaceFuture<'a, ()>;
    /// Atomically apply a stop decision with rule `guard-policy-fail`.
    fn fail<'a>(&'a self, evidence: &'a EvidenceId, rule: &'a str) -> WorkspaceFuture<'a, ()>;
    /// Atomically apply a decision requiring a director child and enqueue its pending reservation.
    fn ask_director<'a>(&'a self, evidence: &'a EvidenceId) -> WorkspaceFuture<'a, ()>;
}

/// Coordinates durable evidence and configured guard actions.
pub struct TaskGuardCoordinator<'a> {
    pub operations: &'a dyn GuardOperations,
}

impl TaskGuardCoordinator<'_> {
    /// Persist each violation in deterministic order, then apply the configured action.
    pub async fn evaluate(
        &self,
        policy: &GuardPolicy,
        snapshot: &GuardSnapshot,
    ) -> Result<Vec<EvidenceId>, WorkError> {
        let evaluation = EvaluationPolicy {
            max_tokens: policy.budget.as_ref().and_then(|v| v.max_total_tokens),
            max_wall_clock_ms: policy.budget.as_ref().and_then(|v| v.max_wall_clock_ms),
            max_proposals: policy.budget.as_ref().and_then(|v| v.max_proposals),
            max_gate_visits: policy.convergence.as_ref().and_then(|v| v.max_gate_visits),
            max_finding_rounds: policy
                .convergence
                .as_ref()
                .and_then(|v| v.max_repeated_finding_rounds),
            stall_timeout_ms: policy.inactivity.as_ref().map(|v| v.stall_timeout_ms),
            heartbeat_backends: policy
                .inactivity
                .as_ref()
                .map_or_else(Vec::new, |v| v.heartbeat_backends.clone()),
        };
        let mut evidence_ids = Vec::new();
        for violation in evaluate_guards(&evaluation, snapshot) {
            let id = self
                .operations
                .save_immutable_guard_evidence(&violation)
                .await?;
            match policy.on_violation {
                ViolationAction::Warn => self.operations.warn(&id).await?,
                ViolationAction::Fail => self.operations.fail(&id, "guard-policy-fail").await?,
                ViolationAction::AskDirector => self.operations.ask_director(&id).await?,
            }
            evidence_ids.push(id);
        }
        Ok(evidence_ids)
    }
}
