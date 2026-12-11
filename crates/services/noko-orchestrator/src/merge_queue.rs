//! Durable two-phase integration of independently reviewed work.
//!
//! The host must provide a sandbox-backed implementation of [`MergeWorkspace`].
//! Its compare-and-swap operation is the cross-process serialization point.
pub mod git;

use std::sync::Arc;

use noko_tasks::{
    KanbanStatus, MergeIntentRecord, MergeOutcome, TaskError, TaskStore, TopicId, WorkItemId,
};

/// Failures in the durable merge queue or its sandbox backend.
#[derive(Debug, thiserror::Error)]
pub enum MergeError {
    #[error(transparent)]
    Task(#[from] TaskError),
    #[error("merge workspace: {0}")]
    Workspace(String),
    #[error("merge intent is missing or belongs to another attempt")]
    IntentMismatch,
    #[error("candidate does not match the reviewed patch")]
    PatchMismatch,
}

/// Successful sandbox preparation and its verified patch-equivalence result.
#[derive(Debug, Clone)]
pub struct PreparedCandidate {
    pub candidate_sha: String,
    pub patch_matches_reviewed: bool,
}

/// Preparation failures that should be reported to the task store.
#[derive(Debug, Clone)]
pub enum Preparation {
    Ready(PreparedCandidate),
    Conflict(String),
    TestFailed(String),
}

/// An owned, cross-process integration lock.
pub trait IntegrationLock: Send {}

/// Security boundary supplied by the host for all untrusted Git and test work.
///
/// Implementations must validate GitBundleDelta inputs before use, disable Git
/// hooks and external filters, isolate subprocesses, and test the candidate in
/// a sandbox. `compare_and_swap` must atomically update only the named ref when
/// its current value equals `expected`. Git's update-ref CAS provides this.
pub trait MergeWorkspace: Send + Sync {
    /// Lock the integration topic until the returned guard is dropped.
    fn lock(&self, topic: &TopicId) -> Result<Box<dyn IntegrationLock>, MergeError>;
    /// Serialize candidate creation and orphan cleanup across processes.
    fn lock_candidates(&self) -> Result<Box<dyn IntegrationLock>, MergeError> {
        Err(MergeError::Workspace(
            "candidate locking is unavailable".into(),
        ))
    }
    /// Delete candidate refs other than those backed by a durable intent.
    fn cleanup_orphan_candidates(&self, _retained: &[String]) -> Result<(), MergeError> {
        Err(MergeError::Workspace(
            "candidate cleanup is unavailable".into(),
        ))
    }
    /// Delete regression-revert refs not backed by a durable intent.
    fn cleanup_orphan_reverts(&self, _retained: &[String]) -> Result<(), MergeError> {
        Err(MergeError::Workspace(
            "revert cleanup is unavailable".into(),
        ))
    }
    /// Validate and import an untrusted bundle before review or preparation.
    fn validate_bundle(
        &self,
        _bundle: &std::path::Path,
        _reviewed: &str,
    ) -> Result<(), MergeError> {
        Err(MergeError::Workspace(
            "bundle validation is unavailable".into(),
        ))
    }
    fn tip(&self, topic: &TopicId) -> Result<String, MergeError>;
    fn prepare(
        &self,
        topic: &TopicId,
        base: &str,
        reviewed: &str,
    ) -> Result<Preparation, MergeError>;
    fn is_ancestor(&self, ancestor: &str, descendant: &str) -> Result<bool, MergeError>;
    /// Run the full regression gate against an immutable integration tip.
    fn verify_integration(&self, _tip: &str) -> Result<bool, MergeError> {
        Err(MergeError::Workspace(
            "integration verification is unavailable".into(),
        ))
    }
    /// Resume or create a durable revert of a failed integration candidate.
    /// The returned commit restores the base tree and has candidate as its parent.
    fn regression_revert(
        &self,
        _base: &str,
        _candidate: &str,
        _item: &WorkItemId,
        _epoch: u64,
    ) -> Result<String, MergeError> {
        Err(MergeError::Workspace(
            "regression revert is unavailable".into(),
        ))
    }
    /// Return an already recorded revert, if a previous regression failed.
    fn pending_regression_revert(
        &self,
        _base: &str,
        _candidate: &str,
        _item: &WorkItemId,
        _epoch: u64,
    ) -> Result<Option<String>, MergeError> {
        Ok(None)
    }
    /// Remove a temporary candidate ref after it is landed or definitively abandoned.
    fn cleanup_landed_candidate(&self, _candidate: &str) -> Result<(), MergeError> {
        Ok(())
    }
    fn compare_and_swap(
        &self,
        topic: &TopicId,
        expected: &str,
        candidate: &str,
    ) -> Result<bool, MergeError>;
}

/// Coordinates a durable intent with an atomic integration-ref update.
pub struct DurableMergeIntegrator {
    store: Arc<dyn TaskStore>,
    workspace: Arc<dyn MergeWorkspace>,
    autonomy_budget: crate::discovery::AutonomyBudget,
    merge_token_limit: u64,
}
impl DurableMergeIntegrator {
    #[must_use]
    pub fn new(
        store: Arc<dyn TaskStore>,
        workspace: Arc<dyn MergeWorkspace>,
        autonomy_budget: crate::discovery::AutonomyBudget,
        merge_token_limit: u64,
    ) -> Self {
        Self {
            store,
            workspace,
            autonomy_budget,
            merge_token_limit,
        }
    }

    /// Recover interrupted regression and red state, then sweep orphaned refs.
    /// A failed regression gate leaves the topic red and returns `false`.
    pub fn startup_recovery(&self, topic: &TopicId) -> Result<bool, MergeError> {
        if self
            .store
            .integration_state(topic)?
            .is_some_and(|state| state.pending_sha.is_some())
        {
            self.recover_pending_regression(topic)?;
        }
        let recovered = if self
            .store
            .integration_state(topic)?
            .is_some_and(|state| state.red)
        {
            self.recover_red(topic)?
        } else {
            true
        };
        self.cleanup_orphan_candidates()?;
        Ok(recovered)
    }

    /// Recover a red branch only after its current tip passes the regression gate.
    pub fn recover_red(&self, topic: &TopicId) -> Result<bool, MergeError> {
        let _lock = self.workspace.lock(topic)?;
        let state = self
            .store
            .integration_state(topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if !state.red || state.pending_sha.is_some() {
            return Err(MergeError::IntentMismatch);
        }
        let tip = self.workspace.tip(topic)?;
        if !self.workspace.verify_integration(&tip)? {
            return Ok(false);
        }
        if self.workspace.tip(topic)? != tip {
            return Err(MergeError::Workspace(
                "integration tip changed during recovery".into(),
            ));
        }
        self.store.clear_integration_red(topic, &tip)?;
        Ok(true)
    }

    /// Remove candidate refs left before intent persistence after an interrupted prepare.
    pub fn cleanup_orphan_candidates(&self) -> Result<(), MergeError> {
        let _lock = self.workspace.lock_candidates()?;
        let mut retained = Vec::new();
        let mut retained_reverts = Vec::new();
        for topic in self.store.list_topics()? {
            if let Some(intent) = self.store.get_merge_intent(&topic.id)? {
                retained_reverts.push(format!(
                    "refs/noko/regression-reverts/{}/{}/{}",
                    intent.item.0, intent.epoch, intent.candidate_sha
                ));
                retained.push(intent.candidate_sha);
            }
        }
        self.workspace.cleanup_orphan_candidates(&retained)?;
        self.workspace.cleanup_orphan_reverts(&retained_reverts)
    }

    /// Prepare a bundle merge without blocking an async executor thread.
    ///
    /// Reservation, validation, and preparation all perform blocking SQLite or
    /// Git operations, so they run together on the blocking pool.
    pub async fn prepare_bundle_merge_async(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
        bundle: &std::path::Path,
    ) -> Result<Option<MergeIntentRecord>, MergeError> {
        let integrator = Self {
            store: Arc::clone(&self.store),
            workspace: Arc::clone(&self.workspace),
            autonomy_budget: self.autonomy_budget.clone(),
            merge_token_limit: self.merge_token_limit,
        };
        let topic = topic.clone();
        let item = *item;
        let bundle = bundle.to_owned();
        tokio::task::spawn_blocking(move || {
            integrator.prepare_bundle_merge(&topic, &item, epoch, &bundle)
        })
        .await
        .map_err(|error| MergeError::Workspace(format!("merge worker failed: {error}")))?
    }

    /// Validate a GitBundleDelta before preparing the reviewed commit.
    pub fn prepare_bundle_merge(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
        bundle: &std::path::Path,
    ) -> Result<Option<MergeIntentRecord>, MergeError> {
        if !self
            .autonomy_budget
            .reserve_tokens(self.merge_token_limit)
            .map_err(|e| MergeError::Workspace(e.to_string()))?
        {
            return Err(MergeError::Workspace(
                "autonomy stopped or budget exhausted".into(),
            ));
        }
        let reviewed = self.store.reviewed_sha(item, epoch)?;
        self.workspace.validate_bundle(bundle, &reviewed)?;
        self.prepare_merge(topic, item, epoch)
    }

    /// Prepare outside the integration ref's critical section and persist the intent.
    fn prepare_merge(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<Option<MergeIntentRecord>, MergeError> {
        let reviewed = self.store.reviewed_sha(item, epoch)?;
        let base = self.workspace.tip(topic)?;
        if self.workspace.is_ancestor(&reviewed, &base)? {
            let _lock = self.workspace.lock(topic)?;
            let tip = self.workspace.tip(topic)?;
            if self.workspace.is_ancestor(&reviewed, &tip)? {
                let intent = MergeIntentRecord {
                    item: *item,
                    epoch,
                    topic: topic.clone(),
                    base_sha: tip.clone(),
                    candidate_sha: tip.clone(),
                    patch_matches_reviewed: true,
                };
                let contained_tip = if let Some(existing) = self.store.get_merge_intent(topic)? {
                    if existing.item != *item
                        || existing.epoch != epoch
                        || existing.base_sha != existing.candidate_sha
                        || !existing.patch_matches_reviewed
                        || !self
                            .workspace
                            .is_ancestor(&reviewed, &existing.candidate_sha)?
                        || !self.workspace.is_ancestor(&existing.candidate_sha, &tip)?
                    {
                        return Err(MergeError::IntentMismatch);
                    }
                    existing.candidate_sha
                } else {
                    self.store.record_merge_intent(intent)?;
                    tip
                };
                self.store.record_merge_outcome(
                    item,
                    epoch,
                    MergeOutcome::AlreadyContained {
                        new_tip_sha: contained_tip,
                    },
                )?;
                return Ok(None);
            }
        }
        let _candidate_lock = self.workspace.lock_candidates()?;
        match self.workspace.prepare(topic, &base, &reviewed)? {
            Preparation::Ready(candidate) => {
                if !candidate.patch_matches_reviewed
                    || candidate.candidate_sha == base
                    || !self
                        .workspace
                        .is_ancestor(&base, &candidate.candidate_sha)?
                {
                    self.record_preparation_failure(
                        topic,
                        item,
                        epoch,
                        MergeOutcome::NeedsReReview,
                    )?;
                    return Err(MergeError::PatchMismatch);
                }
                let intent = MergeIntentRecord {
                    item: *item,
                    epoch,
                    topic: topic.clone(),
                    base_sha: base,
                    candidate_sha: candidate.candidate_sha,
                    patch_matches_reviewed: candidate.patch_matches_reviewed,
                };
                let _lock = self.workspace.lock(topic)?;
                self.store.record_merge_intent(intent.clone())?;
                Ok(Some(intent))
            }
            Preparation::Conflict(summary) => {
                self.record_preparation_failure(
                    topic,
                    item,
                    epoch,
                    MergeOutcome::Conflict { summary },
                )?;
                Ok(None)
            }
            Preparation::TestFailed(summary) => {
                self.record_preparation_failure(
                    topic,
                    item,
                    epoch,
                    MergeOutcome::TestFailed { summary },
                )?;
                Ok(None)
            }
        }
    }

    fn record_preparation_failure(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
        outcome: MergeOutcome,
    ) -> Result<(), MergeError> {
        let _lock = self.workspace.lock(topic)?;
        if self.store.get_merge_intent(topic)?.is_some() {
            return Err(MergeError::IntentMismatch);
        }
        self.store.record_merge_outcome(item, epoch, outcome)?;
        Ok(())
    }

    /// Recover a landed candidate whose regression verification was interrupted.
    pub fn recover_pending_regression(&self, topic: &TopicId) -> Result<MergeOutcome, MergeError> {
        let candidate_lock = self.workspace.lock_candidates()?;
        let _lock = self.workspace.lock(topic)?;
        let intent = self
            .store
            .get_merge_intent(topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if self
            .store
            .get_item(&intent.item)?
            .ok_or(TaskError::NotFound)?
            .status
            != KanbanStatus::VerifyingIntegration
        {
            return Err(MergeError::IntentMismatch);
        }
        self.finish_regression(&intent, candidate_lock.as_ref())
    }

    // The caller holds the candidate lock before the topic lock.
    fn finish_regression(
        &self,
        intent: &MergeIntentRecord,
        _candidate_lock: &dyn IntegrationLock,
    ) -> Result<MergeOutcome, MergeError> {
        let saved_revert = self.workspace.pending_regression_revert(
            &intent.base_sha,
            &intent.candidate_sha,
            &intent.item,
            intent.epoch,
        )?;
        let current = self.workspace.tip(&intent.topic)?;
        let state = self
            .store
            .integration_state(&intent.topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if state.pending_sha.as_deref() != Some(intent.candidate_sha.as_str()) {
            return Err(MergeError::IntentMismatch);
        }
        let revert = if let Some(revert) = saved_revert {
            self.store
                .mark_integration_red(&intent.topic, &intent.candidate_sha)?;
            revert
        } else {
            if current != intent.candidate_sha {
                return Err(MergeError::Workspace(
                    "integration tip changed before regression".into(),
                ));
            }
            if !state.red && self.workspace.verify_integration(&current)? {
                if self.workspace.tip(&intent.topic)? != current {
                    return Err(MergeError::Workspace(
                        "integration tip changed during regression".into(),
                    ));
                }
                let outcome = MergeOutcome::RegressionPassed;
                self.store
                    .record_merge_outcome(&intent.item, intent.epoch, outcome.clone())?;
                return Ok(outcome);
            }
            self.store
                .mark_integration_red(&intent.topic, &intent.candidate_sha)?;
            self.workspace.regression_revert(
                &intent.base_sha,
                &intent.candidate_sha,
                &intent.item,
                intent.epoch,
            )?
        };
        if current != revert
            && (current != intent.candidate_sha
                || !self.workspace.compare_and_swap(
                    &intent.topic,
                    &intent.candidate_sha,
                    &revert,
                )?)
        {
            return Err(MergeError::Workspace(
                "integration tip changed before regression revert".into(),
            ));
        }
        let outcome = MergeOutcome::RegressionFailed { revert_sha: revert };
        self.store
            .record_merge_outcome(&intent.item, intent.epoch, outcome.clone())?;
        let mut retained = Vec::new();
        for topic in self.store.list_topics()? {
            if let Some(other) = self.store.get_merge_intent(&topic.id)? {
                retained.push(format!(
                    "refs/noko/regression-reverts/{}/{}/{}",
                    other.item.0, other.epoch, other.candidate_sha
                ));
            }
        }
        self.workspace.cleanup_orphan_reverts(&retained)?;
        Ok(outcome)
    }

    /// Commit or recover a previously persisted intent without merging twice.
    pub fn commit_merge(&self, requested: &MergeIntentRecord) -> Result<MergeOutcome, MergeError> {
        let candidate_lock = self.workspace.lock_candidates()?;
        let _lock = self.workspace.lock(&requested.topic)?;
        let intent = self
            .store
            .get_merge_intent(&requested.topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if intent.item != requested.item
            || intent.epoch != requested.epoch
            || intent.base_sha != requested.base_sha
            || intent.candidate_sha != requested.candidate_sha
        {
            return Err(MergeError::IntentMismatch);
        }
        if self
            .store
            .get_item(&intent.item)?
            .ok_or(TaskError::NotFound)?
            .status
            == KanbanStatus::VerifyingIntegration
        {
            return self.finish_regression(&intent, candidate_lock.as_ref());
        }
        self.store.reviewed_sha(&intent.item, intent.epoch)?;
        let tip = self.workspace.tip(&intent.topic)?;
        if self.workspace.is_ancestor(&intent.candidate_sha, &tip)? {
            self.workspace
                .cleanup_landed_candidate(&intent.candidate_sha)?;
            let outcome = MergeOutcome::Merged {
                new_tip_sha: intent.candidate_sha.clone(),
            };
            self.store
                .record_merge_outcome(&intent.item, intent.epoch, outcome)?;
            return self.finish_regression(&intent, candidate_lock.as_ref());
        }
        if tip != intent.base_sha
            || !self.workspace.compare_and_swap(
                &intent.topic,
                &intent.base_sha,
                &intent.candidate_sha,
            )?
        {
            let current = self.workspace.tip(&intent.topic)?;
            if current == intent.base_sha {
                return Err(MergeError::Workspace(
                    "integration ref update failed without a concurrent advance".into(),
                ));
            }
            // Another process may have committed this exact intent while we waited.
            if self
                .workspace
                .is_ancestor(&intent.candidate_sha, &current)?
            {
                self.workspace
                    .cleanup_landed_candidate(&intent.candidate_sha)?;
                let outcome = MergeOutcome::Merged {
                    new_tip_sha: intent.candidate_sha.clone(),
                };
                self.store
                    .record_merge_outcome(&intent.item, intent.epoch, outcome)?;
                return self.finish_regression(&intent, candidate_lock.as_ref());
            }
            let outcome = MergeOutcome::StaleBase {
                current_tip_sha: current,
            };
            self.workspace
                .cleanup_landed_candidate(&intent.candidate_sha)?;
            self.store
                .record_merge_outcome(&intent.item, intent.epoch, outcome.clone())?;
            return Ok(outcome);
        }
        self.workspace
            .cleanup_landed_candidate(&intent.candidate_sha)?;
        let outcome = MergeOutcome::Merged {
            new_tip_sha: intent.candidate_sha.clone(),
        };
        self.store
            .record_merge_outcome(&intent.item, intent.epoch, outcome)?;
        self.finish_regression(&intent, candidate_lock.as_ref())
    }

    /// Abort only when the candidate has not already reached the integration ref.
    pub fn abort_merge(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<(), MergeError> {
        let candidate_lock = self.workspace.lock_candidates()?;
        let _lock = self.workspace.lock(topic)?;
        let intent = self
            .store
            .get_merge_intent(topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if intent.item != *item || intent.epoch != epoch {
            return Err(MergeError::IntentMismatch);
        }
        if self
            .store
            .get_item(item)?
            .ok_or(TaskError::NotFound)?
            .status
            == KanbanStatus::VerifyingIntegration
        {
            self.finish_regression(&intent, candidate_lock.as_ref())?;
            return Ok(());
        }
        let tip = self.workspace.tip(topic)?;
        if self.workspace.is_ancestor(&intent.candidate_sha, &tip)? {
            self.workspace
                .cleanup_landed_candidate(&intent.candidate_sha)?;
            self.store.record_merge_outcome(
                item,
                epoch,
                MergeOutcome::Merged {
                    new_tip_sha: intent.candidate_sha.clone(),
                },
            )?;
            self.finish_regression(&intent, candidate_lock.as_ref())?;
        } else {
            self.workspace
                .cleanup_landed_candidate(&intent.candidate_sha)?;
            self.store.abort_merge_intent(item, epoch)?;
        }
        Ok(())
    }

    /// Cancel a pending merge or recover it if the candidate already landed.
    pub fn cancel_merge(
        &self,
        topic: &TopicId,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<KanbanStatus, MergeError> {
        let candidate_lock = self.workspace.lock_candidates()?;
        let _lock = self.workspace.lock(topic)?;
        let intent = self
            .store
            .get_merge_intent(topic)?
            .ok_or(MergeError::IntentMismatch)?;
        if intent.item != *item || intent.epoch != epoch {
            return Err(MergeError::IntentMismatch);
        }
        if self
            .store
            .get_item(item)?
            .ok_or(TaskError::NotFound)?
            .status
            == KanbanStatus::VerifyingIntegration
        {
            self.finish_regression(&intent, candidate_lock.as_ref())?;
            return Ok(self
                .store
                .get_item(item)?
                .ok_or(TaskError::NotFound)?
                .status);
        }
        let tip = self.workspace.tip(topic)?;
        if self.workspace.is_ancestor(&intent.candidate_sha, &tip)? {
            self.workspace
                .cleanup_landed_candidate(&intent.candidate_sha)?;
            self.store.record_merge_outcome(
                item,
                epoch,
                MergeOutcome::Merged {
                    new_tip_sha: intent.candidate_sha.clone(),
                },
            )?;
            self.finish_regression(&intent, candidate_lock.as_ref())?;
            return Ok(self
                .store
                .get_item(item)?
                .ok_or(TaskError::NotFound)?
                .status);
        }
        self.workspace
            .cleanup_landed_candidate(&intent.candidate_sha)?;
        self.store.abort_merge_intent(item, epoch)?;
        let current = self.store.get_item(item)?.ok_or(TaskError::NotFound)?;
        Ok(self
            .store
            .set_status(item, KanbanStatus::Cancelled, current.revision)?
            .status)
    }
}
