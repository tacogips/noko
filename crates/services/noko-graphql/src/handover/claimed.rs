//! Runtime-gated access to a durable session claim.
use super::{HandoverRuntimeBinding, RuntimeAttempt};
use noko_session::{
    AcceptedReviewReceipt, ClaimedSessionStore, ExecutionId, InvocationKey, LocalFanoutReceipt,
    LocalFanoutWave, NestedInvocation, SessionId, SessionSnapshot, SessionStatus, StoreError,
};
use noko_store_sqlite::{SqliteStore, attempt_proof::ClaimedStore};

pub(super) struct GatedClaim<'a> {
    pub store: &'a SqliteStore,
    pub attempt: &'a RuntimeAttempt,
    pub binding: &'a HandoverRuntimeBinding,
    pub owner: &'a str,
    pub generation: &'a str,
    /// An admitted child (callee or local branch) claim of this attempt. Its
    /// writes pass the same runtime gate as the writes of the root session.
    pub child: Option<(SessionId, Box<dyn ClaimedSessionStore + 'a>)>,
}
impl GatedClaim<'_> {
    fn with<T>(
        &self,
        expected: &SessionSnapshot,
        cancelling: bool,
        f: impl FnOnce(&dyn ClaimedSessionStore) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let session = self
            .child
            .as_ref()
            .map_or(self.binding.session_id.as_str(), |(id, _)| id.as_str());
        if expected.session_id.as_str() != session {
            return Err(StoreError::InvocationConflict);
        }
        self.attempt
            .claimed_fenced(self.binding, cancelling, || match &self.child {
                Some((_, claim)) => f(claim.as_ref()),
                None => f(&ClaimedStore::bind(
                    self.store,
                    expected,
                    self.owner,
                    self.generation,
                )?),
            })
    }
    /// [`Self::with`] for a write that moves the session to `next`.
    fn advance<T>(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        f: impl FnOnce(&dyn ClaimedSessionStore) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if next.session_id != expected.session_id {
            return Err(StoreError::InvocationConflict);
        }
        self.with(expected, next.status == SessionStatus::Cancelled, f)
    }
}
mod git;

impl ClaimedSessionStore for GatedClaim<'_> {
    fn git_finalization(&self) -> Option<&dyn noko_session::GitFinalizationStore> {
        Some(self)
    }
    fn is_local_fanout_child(&self, e: &SessionSnapshot) -> Result<bool, StoreError> {
        self.with(e, false, |c| c.is_local_fanout_child(e))
    }
    fn record_route(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
        identity: &str,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.record_route(e, id, identity))
    }
    fn save_claimed(&self, e: &SessionSnapshot, n: &SessionSnapshot) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.save_claimed(e, n))
    }
    fn release_claimed(&self, e: &SessionSnapshot, n: &SessionSnapshot) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.release_claimed(e, n))
    }
    fn cancel_claimed_family(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.cancel_claimed_family(e, n))
    }
    fn transfer_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.transfer_claimed(e, n, id))
    }
    fn settle_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
        review: bool,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.settle_claimed(e, n, id, review))
    }
    fn publish_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
        release: bool,
        receipt: Option<&AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.publish_claimed(e, n, id, release, receipt))
    }
    fn resume_staged_publication(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.resume_staged_publication(e, id))
    }
    fn check_review_stage(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
    ) -> Result<bool, StoreError> {
        self.with(e, false, |c| c.check_review_stage(e, id))
    }
    fn prepare_empty_fanout(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
        group: &str,
        join: &noko_workflow::model::StepId,
        context: &serde_json::Value,
        shared_workspace: bool,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| {
            c.prepare_empty_fanout(e, id, group, join, context, shared_workspace)
        })
    }
    fn settle_fanout(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
        group: &str,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.settle_fanout(e, n, id, group))
    }
    fn pin_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.pin_local_fanout(e, wave))
    }
    fn load_local_fanout(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
        group: &str,
    ) -> Result<LocalFanoutWave, StoreError> {
        self.with(e, false, |c| c.load_local_fanout(e, id, group))
    }
    fn resume_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.resume_local_fanout(e, wave))
    }
    fn recover_local_fanout(
        &self,
        e: &SessionSnapshot,
        id: &ExecutionId,
        group: &str,
    ) -> Result<LocalFanoutWave, StoreError> {
        self.with(e, false, |c| c.recover_local_fanout(e, id, group))
    }
    fn verify_local_fanout_wave(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.verify_local_fanout_wave(e, wave))
    }
    fn read_local_fanout_receipts(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<Vec<(InvocationKey, LocalFanoutReceipt)>, StoreError> {
        self.with(e, false, |c| c.read_local_fanout_receipts(e, wave))
    }
    fn skip_local_fanout_branch(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        receipt: &LocalFanoutReceipt,
    ) -> Result<NestedInvocation, StoreError> {
        self.with(e, false, |c| {
            c.skip_local_fanout_branch(e, wave, key, receipt)
        })
    }
    fn fence_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        reason: &str,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.fence_local_fanout(e, wave, reason))
    }
    fn unsettled_local_fanout_descendant(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<Option<SessionId>, StoreError> {
        self.with(e, false, |c| c.unsettled_local_fanout_descendant(e, wave))
    }
    fn fail_unsettled_local_fanout(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        wave: &LocalFanoutWave,
        reason: &str,
        receipt: Option<&AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| {
            c.fail_unsettled_local_fanout(e, n, wave, reason, receipt)
        })
    }
    fn hold_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.with(e, false, |c| c.hold_local_fanout(e, wave))
    }
    fn reserve_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
    ) -> Result<NestedInvocation, StoreError> {
        self.with(e, false, |c| c.reserve_local_fanout(e, wave, key))
    }
    fn admit_local_fanout_child(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        initial: &SessionSnapshot,
        child_generation: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        self.with(e, false, |c| {
            c.admit_local_fanout_child(e, wave, key, initial, child_generation)
        })
    }
    fn bind_local_fanout_child<'s>(
        &'s self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        child: &SessionSnapshot,
        child_generation: &str,
    ) -> Result<Box<dyn ClaimedSessionStore + 's>, StoreError> {
        // The parent claim verifies that the wave names this child.
        self.with(e, false, |c| {
            c.bind_local_fanout_child(e, wave, key, child, child_generation)
                .map(|_| ())
        })?;
        let claim = ClaimedStore::bind(self.store, child, self.owner, child_generation)?;
        Ok(Box::new(GatedClaim {
            store: self.store,
            attempt: self.attempt,
            binding: self.binding,
            owner: self.owner,
            generation: self.generation,
            child: Some((child.session_id.clone(), Box::new(claim))),
        }))
    }
    fn settle_local_fanout(
        &self,
        e: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        receipt: &LocalFanoutReceipt,
    ) -> Result<NestedInvocation, StoreError> {
        self.with(e, false, |c| c.settle_local_fanout(e, wave, key, receipt))
    }
    fn publish_local_fanout(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        wave: &LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| c.publish_local_fanout(e, n, wave))
    }
    fn publish_local_fanout_with_evidence(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        wave: &LocalFanoutWave,
        evidence: &serde_json::Value,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| {
            c.publish_local_fanout_with_evidence(e, n, wave, evidence)
        })
    }
    fn publish_reviewed_local_fanout(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        wave: &LocalFanoutWave,
        receipt: &AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        self.advance(e, n, |c| {
            c.publish_reviewed_local_fanout(e, n, wave, receipt)
        })
    }
}
