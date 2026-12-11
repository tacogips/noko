//! Git lineage of a gated claim: every write passes the runtime gate first.
use super::GatedClaim;
use noko_session::{
    GitAttemptRecord, GitAttemptRequest, GitCommitPredecessorReceipt, GitCommitPredecessorRequest,
    GitDisposition, GitFinalizationReceipt, GitFinalizationStore, GitLineageError, SessionId,
    SessionSnapshot, SessionStatus, StoreError,
};

impl GatedClaim<'_> {
    fn git<T>(
        &self,
        session: &SessionId,
        cancelling: bool,
        f: impl FnOnce(&dyn GitFinalizationStore) -> Result<T, GitLineageError>,
    ) -> Result<T, GitLineageError> {
        let expected = self.store_snapshot(session)?;
        let mut outcome = None;
        self.with(&expected, cancelling, |claim| {
            let lineage = claim.git_finalization();
            outcome = Some(lineage.map_or(Err(GitLineageError::Unsupported), f));
            Ok(())
        })?;
        outcome.unwrap_or(Err(GitLineageError::Unresolved))
    }

    fn store_snapshot(&self, session: &SessionId) -> Result<SessionSnapshot, StoreError> {
        use noko_session::SessionStore;
        let bound = self
            .child
            .as_ref()
            .map_or(self.binding.session_id.as_str(), |(id, _)| id.as_str());
        if session.as_str() != bound {
            return Err(StoreError::InvocationConflict);
        }
        self.store.load(session)
    }
}

impl GitFinalizationStore for GatedClaim<'_> {
    fn stage_git_attempt(
        &self,
        request: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.git(&request.session_id, false, |git| {
            git.stage_git_attempt(request)
        })
    }
    fn settle_git_attempt(
        &self,
        record: &GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &GitDisposition,
    ) -> Result<(), GitLineageError> {
        self.git(
            &record.binding.session_id,
            next.status == SessionStatus::Cancelled,
            |git| git.settle_git_attempt(record, expected, next, disposition),
        )
    }
    fn git_commit_predecessor_receipt(
        &self,
        request: &GitCommitPredecessorRequest,
    ) -> Result<Option<GitCommitPredecessorReceipt>, GitLineageError> {
        self.git(&request.transport.session_id, false, |git| {
            git.git_commit_predecessor_receipt(request)
        })
    }
    fn git_finalization_receipts(
        &self,
        session: &SessionId,
    ) -> Result<Vec<GitFinalizationReceipt>, GitLineageError> {
        self.git(session, false, |git| git.git_finalization_receipts(session))
    }
}

#[cfg(all(test, unix))]
#[path = "git_tests.rs"]
mod tests;
