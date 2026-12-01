//! Runtime-gated access to a durable session claim.
use super::{HandoverRuntimeBinding, RuntimeAttempt};
use noko_session::{
    AcceptedReviewReceipt, ClaimedSessionStore, ExecutionId, SessionSnapshot, SessionStatus,
    StoreError,
};
use noko_store_sqlite::{SqliteStore, attempt_proof::ClaimedStore};

pub(super) struct GatedClaim<'a> {
    pub store: &'a SqliteStore,
    pub attempt: &'a RuntimeAttempt,
    pub binding: &'a HandoverRuntimeBinding,
    pub owner: &'a str,
    pub generation: &'a str,
}
impl GatedClaim<'_> {
    fn with<T>(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        f: impl FnOnce(&ClaimedStore<'_>) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        if expected.session_id.as_str() != self.binding.session_id
            || next.session_id != expected.session_id
        {
            return Err(StoreError::InvocationConflict);
        }
        self.attempt.claimed_fenced(
            self.binding,
            next.status == SessionStatus::Cancelled,
            || {
                let claim = ClaimedStore::bind(self.store, expected, self.owner, self.generation)?;
                f(&claim)
            },
        )
    }
}
impl ClaimedSessionStore for GatedClaim<'_> {
    fn save_claimed(&self, e: &SessionSnapshot, n: &SessionSnapshot) -> Result<(), StoreError> {
        self.with(e, n, |c| c.save_claimed(e, n))
    }
    fn release_claimed(&self, e: &SessionSnapshot, n: &SessionSnapshot) -> Result<(), StoreError> {
        self.with(e, n, |c| c.release_claimed(e, n))
    }
    fn transfer_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.with(e, n, |c| c.transfer_claimed(e, n, id))
    }
    fn settle_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
        review: bool,
    ) -> Result<(), StoreError> {
        self.with(e, n, |c| c.settle_claimed(e, n, id, review))
    }
    fn publish_claimed(
        &self,
        e: &SessionSnapshot,
        n: &SessionSnapshot,
        id: &ExecutionId,
        release: bool,
        receipt: Option<&AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.with(e, n, |c| c.publish_claimed(e, n, id, release, receipt))
    }
}
