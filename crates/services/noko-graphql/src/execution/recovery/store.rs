//! The store view of one resumed run: owner, admission and claim bound.
use super::*;

pub(super) struct RecoveryStore<'a> {
    pub(super) store: &'a SqliteStore,
    pub(super) id: &'a SessionId,
    pub(super) owner: &'a str,
    pub(super) name: &'a str,
    pub(super) metadata: &'a serde_json::Value,
    pub(super) admission: Option<&'a serde_json::Value>,
    pub(super) lineage: RecoveryLineage,
    pub(super) adopted: Option<&'a noko_session::GitAttemptRecord>,
    pub(super) generation: &'a str,
    pub(super) child_route: Option<&'a str>,
    /// Host routes, by node, that local branches may record besides the
    /// registered agent driver.
    pub(super) branch_routes: &'a [(noko_workflow::model::NodeId, String)],
    /// An acknowledged resume changed the reason of the run's lineage.
    pub(super) reason_changed: bool,
    pub(super) staged_fanout: Option<(
        &'a noko_session::ExecutionId,
        &'a noko_workflow::model::StepId,
    )>,
}
impl noko_session::GitFinalizationStore for RecoveryStore<'_> {
    fn stage_git_attempt(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if &request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.stage_git_attempt(request, self.owner)
    }
    fn git_attempt_for_reentry(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if &request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        let record = self
            .adopted
            .filter(|record| &record.binding == request)
            .ok_or(noko_session::GitLineageError::InvocationConflict)?;
        let snapshot = self.load(self.id)?;
        noko_store_sqlite::attempt_proof::ClaimedStore::bind(
            self.store,
            &snapshot,
            self.owner,
            self.generation,
        )?;
        Ok(record.clone())
    }
    fn settle_git_attempt(
        &self,
        record: &noko_session::GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &noko_session::GitDisposition,
    ) -> Result<(), noko_session::GitLineageError> {
        if &record.binding.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        if self.adopted != Some(record) {
            return Err(noko_session::GitLineageError::InvocationConflict);
        }
        self.store
            .immediate_transaction(|tx| {
                noko_store_sqlite::git_lineage::settle_adopted(
                    tx,
                    record,
                    self.owner,
                    expected,
                    next,
                    disposition,
                    self.generation,
                )
                .map_err(|_| StoreError::InvocationConflict)
            })
            .map_err(Into::into)
    }
    fn git_finalization_receipts(
        &self,
        session: &SessionId,
    ) -> Result<Vec<noko_session::GitFinalizationReceipt>, noko_session::GitLineageError> {
        if session != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.git_finalization_receipts(session, self.owner)
    }
}
impl SessionStore for RecoveryStore<'_> {
    fn merge_queued_manager_messages(
        &self,
        snapshot: &mut SessionSnapshot,
    ) -> Result<(), StoreError> {
        if &snapshot.session_id != self.id {
            return Ok(());
        }
        self.store.merge_monitor_queue(snapshot, self.owner)
    }
    fn is_fanout_child(&self, snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        self.store.is_fanout_child(snapshot)
    }
    fn git_finalization_store(&self) -> Option<&dyn noko_session::GitFinalizationStore> {
        Some(self)
    }
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        if id != self.id {
            return self.load_descendant(id);
        }
        let loaded = self
            .store
            .load_owned_snapshot_with_admission(id, self.owner)?
            .ok_or_else(|| StoreError::InvalidHistory("recovery ownership changed".into()))?;
        let mut snapshot = loaded.snapshot;
        if loaded.workflow_name != self.name
            || loaded.admission.as_ref() != self.admission
            || [
                "_nokoRecoveryWitness",
                "_nokoLoopOverrideVersion",
                "_nokoDefaultTimeoutVersion",
                "_nokoStallOverrideVersion",
                "_nokoLaunchOverridesVersion",
                "_nokoEntryStep",
                noko_runner::loop_guard::DISABLE_DEFAULT_GUARD_KEY,
            ]
            .into_iter()
            .any(|key| snapshot.metadata.get(key) != self.metadata.get(key))
        {
            return Err(StoreError::InvalidHistory(
                "execution admission changed before recovery".into(),
            ));
        }
        // The pinned wave must retain its captured snapshot until publication.
        // Once publication advances to the join or ends the session, attach lineage
        // under the same generation before another claimed transition.
        if snapshot.recovery_lineage.is_none()
            && self.staged_fanout.is_some_and(|(execution, join)| {
                (snapshot.current_step_id.as_ref() == Some(join) || snapshot.status.is_terminal())
                    && snapshot.executions.iter().any(|entry| {
                        &entry.execution_id == execution
                            && entry.status != noko_session::ExecutionStatus::Running
                    })
            })
        {
            let mut next = snapshot.clone();
            next.recovery_lineage = Some(self.lineage.clone());
            noko_store_sqlite::attempt_proof::save_claimed(
                self.store,
                &snapshot,
                &next,
                self.owner,
                self.generation,
            )?;
            snapshot = next;
        } else if self.reason_changed
            && self.staged_fanout.is_some_and(|(execution, join)| {
                (snapshot.current_step_id.as_ref() == Some(join) || snapshot.status.is_terminal())
                    && snapshot.executions.iter().any(|entry| {
                        &entry.execution_id == execution
                            && entry.status != noko_session::ExecutionStatus::Running
                    })
            })
            && snapshot
                .recovery_lineage
                .as_ref()
                .is_some_and(|stored| stored.reason != self.lineage.reason)
        {
            // A second acknowledged resume records its own reason.
            let mut next = snapshot.clone();
            if let Some(lineage) = next.recovery_lineage.as_mut() {
                lineage.reason = self.lineage.reason.clone();
            }
            noko_store_sqlite::attempt_proof::save_claimed(
                self.store,
                &snapshot,
                &next,
                self.owner,
                self.generation,
            )?;
            snapshot = next;
        }
        Ok(snapshot)
    }
    fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        if session != self.id {
            return Err(StoreError::InvalidId);
        }
        self.store
            .reserve_attempt_proof(session, self.owner, execution)
    }
    fn settle_attempt_proof(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        if session != self.id {
            return Err(StoreError::InvalidId);
        }
        self.store
            .settle_attempt_proof(session, self.owner, execution)
    }
    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<Option<noko_session::AcceptedReviewReceipt>, StoreError> {
        self.store.review_receipt(session, execution)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        let mut snapshot = snapshot.clone();
        if snapshot.recovery_lineage.is_none() {
            snapshot.recovery_lineage = Some(self.lineage.clone());
        }
        self.store.save(&snapshot)
    }
}
impl noko_session::ReviewPublisher for RecoveryStore<'_> {
    fn save_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        let mut snapshot = snapshot.clone();
        if snapshot.recovery_lineage.is_none() {
            snapshot.recovery_lineage = Some(self.lineage.clone());
        }
        self.store.save_review_publication(
            &snapshot,
            &noko_store_sqlite::session::ReviewPublication::Stage {
                snapshot: &snapshot,
                execution,
            },
        )
    }
    fn check_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
    ) -> Result<bool, StoreError> {
        noko_session::ReviewPublisher::check_review_stage(self.store, snapshot, execution)
    }
    fn save_published_review(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
        receipt: &noko_session::AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        let mut snapshot = snapshot.clone();
        if snapshot.recovery_lineage.is_none() {
            snapshot.recovery_lineage = Some(self.lineage.clone());
        }
        self.store.save_review_publication(
            &snapshot,
            &noko_store_sqlite::session::ReviewPublication::Receipt {
                snapshot: &snapshot,
                execution,
                receipt,
            },
        )
    }
}
