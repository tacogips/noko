//! Explicit capability for durable, generation-fenced session execution.
use crate::{AcceptedReviewReceipt, ExecutionId, SessionSnapshot, StoreError};
use noko_workflow::model::StepId;
use serde_json::Value;

/// A host-admitted claim. Implementations must atomically enforce the exact
/// generation and expected snapshot for every operation; no local fallback exists.
pub trait ClaimedSessionStore: Send + Sync {
    /// Whether this exact claim is a locally admitted fanout child.
    fn is_local_fanout_child(&self, _expected: &SessionSnapshot) -> Result<bool, StoreError> {
        Ok(false)
    }
    /// Record host-authenticated route evidence under this exact active claim.
    fn record_route(
        &self,
        _expected: &SessionSnapshot,
        _execution: &ExecutionId,
        _identity: &str,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed route recording unsupported".into(),
        ))
    }
    fn save_claimed(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
    ) -> Result<(), StoreError>;
    /// Atomically persist a terminal or suspended boundary and release a reserved claim.
    fn release_claimed(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
    ) -> Result<(), StoreError>;
    fn transfer_claimed(
        &self,
        expected: &SessionSnapshot,
        running: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<(), StoreError>;
    fn settle_claimed(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        execution: &ExecutionId,
        review: bool,
    ) -> Result<(), StoreError>;
    /// Pin an empty fanout under this claim; unsupported stores fail closed.
    fn prepare_empty_fanout(
        &self,
        _expected: &SessionSnapshot,
        _execution: &ExecutionId,
        _group: &str,
        _join: &StepId,
        _context: &Value,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("claimed fanout unsupported".into()))
    }
    /// Pin the complete local plan against the exact running parent snapshot.
    fn pin_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Recover the pinned plan under the active claim without re-evaluating input.
    fn load_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _execution: &ExecutionId,
        _group: &str,
    ) -> Result<crate::LocalFanoutWave, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Restore a settled staged fanout attempt after acquiring a replacement claim.
    fn resume_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout recovery unsupported".into(),
        ))
    }
    /// Load the immutable pinned wave and reactivate its settled source atomically.
    fn recover_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _execution: &ExecutionId,
        _group: &str,
    ) -> Result<crate::LocalFanoutWave, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout recovery unsupported".into(),
        ))
    }
    /// Verify the complete pinned wave under the active claim as a barrier: every
    /// member must be prepared and unfenced before any branch is admitted.
    fn verify_local_fanout_wave(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Read digest-verified terminal receipts in pinned wave order under the claim.
    fn read_local_fanout_receipts(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<Vec<(crate::InvocationKey, crate::LocalFanoutReceipt)>, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Record an idempotent skipped receipt for an unadmitted branch with no child.
    /// It must have no output or failure kind, and nonempty blockers must be failed
    /// dependencies, or the wave must have failed under the fail-fast policy.
    fn skip_local_fanout_branch(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _key: &crate::InvocationKey,
        _receipt: &crate::LocalFanoutReceipt,
    ) -> Result<crate::NestedInvocation, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Fence every nonterminal branch with the given recovery reason; replaying
    /// the same reason is idempotent and the whole-wave barrier must reject it.
    fn fence_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _reason: &str,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Hold a wave only when each branch is terminal, suspended, or unadmitted
    /// and blocked solely by suspended or unreceipted dependencies. Atomically
    /// release the claim to reserved without changing the snapshot; fail closed
    /// if no attempt is settled.
    fn hold_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Reserve or replay one member of the pinned plan under the active claim.
    fn reserve_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _key: &crate::InvocationKey,
    ) -> Result<crate::NestedInvocation, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Atomically reserve a pinned branch and admit its immutable initial child snapshot.
    /// Replays return the current child only when the initial snapshot matches.
    fn admit_local_fanout_child(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _key: &crate::InvocationKey,
        _initial: &SessionSnapshot,
        _child_generation: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        Err(StoreError::Backend(
            "local fanout child admission unsupported".into(),
        ))
    }
    /// Bind a capability to an admitted child under this parent claim.
    fn bind_local_fanout_child<'s>(
        &'s self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _key: &crate::InvocationKey,
        _child: &SessionSnapshot,
        _child_generation: &str,
    ) -> Result<Box<dyn ClaimedSessionStore + 's>, StoreError> {
        Err(StoreError::Backend(
            "local fanout child admission unsupported".into(),
        ))
    }
    /// Record or replay the terminal receipt for a reserved branch.
    fn settle_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
        _key: &crate::InvocationKey,
        _receipt: &crate::LocalFanoutReceipt,
    ) -> Result<crate::NestedInvocation, StoreError> {
        Err(StoreError::Backend(
            "claimed local fanout unsupported".into(),
        ))
    }
    /// Atomically publish the policy decision for a pinned local wave.
    /// Successful joins advance to the pinned join; failed joins terminalize the parent.
    fn publish_local_fanout(
        &self,
        _expected: &SessionSnapshot,
        _next: &SessionSnapshot,
        _wave: &crate::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "local fanout publication unsupported".into(),
        ))
    }
    /// Atomically complete the source and deliver its pinned fanout join.
    fn settle_fanout(
        &self,
        _expected: &SessionSnapshot,
        _next: &SessionSnapshot,
        _execution: &ExecutionId,
        _group: &str,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("claimed fanout unsupported".into()))
    }
    fn publish_claimed(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        execution: &ExecutionId,
        release: bool,
        receipt: Option<&AcceptedReviewReceipt>,
    ) -> Result<(), StoreError>;
}
