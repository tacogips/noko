//! Git lineage fenced by a session claim. The generation always comes from the
//! bound claim, never from the caller.
use super::ClaimedStore;
use crate::{git_lineage, git_predecessor_read};
use noko_session::{
    GitAttemptRecord, GitAttemptRequest, GitCommitPredecessorReceipt, GitCommitPredecessorRequest,
    GitDisposition, GitFinalizationReceipt, GitFinalizationStore, GitLineageError, SessionId,
    SessionSnapshot,
};

impl ClaimedStore<'_> {
    fn bound(&self, session: &SessionId) -> Result<(), GitLineageError> {
        if session == &self.session {
            Ok(())
        } else {
            Err(GitLineageError::Unresolved)
        }
    }
}

impl GitFinalizationStore for ClaimedStore<'_> {
    fn stage_git_attempt(
        &self,
        request: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.bound(&request.session_id)?;
        git_lineage::run(self.store, |tx| {
            git_lineage::stage_claimed(tx, request, &self.owner, &self.generation)
        })
    }
    fn settle_git_attempt(
        &self,
        record: &GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &GitDisposition,
    ) -> Result<(), GitLineageError> {
        self.bound(&record.binding.session_id)?;
        git_lineage::run(self.store, |tx| {
            git_lineage::settle_claimed(
                tx,
                record,
                &self.owner,
                expected,
                next,
                disposition,
                &self.generation,
            )
        })
    }
    fn git_commit_predecessor_receipt(
        &self,
        request: &GitCommitPredecessorRequest,
    ) -> Result<Option<GitCommitPredecessorReceipt>, GitLineageError> {
        self.bound(&request.transport.session_id)?;
        let mut request = request.clone();
        request.claim_generation = Some(self.generation.clone());
        git_lineage::run(self.store, |tx| {
            git_predecessor_read::read(tx, &request, &self.owner)
        })
    }
    fn git_finalization_receipts(
        &self,
        session: &SessionId,
    ) -> Result<Vec<GitFinalizationReceipt>, GitLineageError> {
        self.bound(session)?;
        self.store.git_finalization_receipts(session, &self.owner)
    }
}
