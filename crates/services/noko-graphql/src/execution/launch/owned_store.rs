//! The session store view bound to one admitted launch and its owner.
use super::*;
use noko_sqlitex::turso::params;

pub(super) struct OwnedStore<'a> {
    pub(super) store: &'a SqliteStore,
    pub(super) id: SessionId,
    pub(super) owner: &'a str,
    pub(super) name: &'a str,
    pub(super) admission: &'a serde_json::Value,
    pub(super) created: Mutex<bool>,
    pub(super) inbound: Option<&'a super::TrustedInboundEvent>,
    pub(super) receipt_error: Mutex<Option<&'static str>>,
    pub(super) lineage: Option<(SessionId, SessionId)>,
    pub(super) serve_admission: bool,
}
impl noko_session::GitFinalizationStore for OwnedStore<'_> {
    fn stage_git_attempt(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.stage_git_attempt(request, self.owner)
    }
    fn git_attempt_for_reentry(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.git_attempt_for_reentry(request, self.owner)
    }
    fn settle_git_attempt(
        &self,
        record: &noko_session::GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &noko_session::GitDisposition,
    ) -> Result<(), noko_session::GitLineageError> {
        if record.binding.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store
            .settle_git_attempt(record, self.owner, expected, next, disposition)
    }
    fn git_commit_predecessor_receipt(
        &self,
        request: &noko_session::GitCommitPredecessorRequest,
    ) -> Result<Option<noko_session::GitCommitPredecessorReceipt>, noko_session::GitLineageError>
    {
        if request.transport.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store
            .git_commit_predecessor_receipt(request, self.owner)
    }
    fn git_finalization_receipts(
        &self,
        session: &SessionId,
    ) -> Result<Vec<noko_session::GitFinalizationReceipt>, noko_session::GitLineageError> {
        if session != &self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.git_finalization_receipts(session, self.owner)
    }
}
impl SessionStore for OwnedStore<'_> {
    fn merge_queued_manager_messages(
        &self,
        snapshot: &mut SessionSnapshot,
    ) -> Result<(), StoreError> {
        if snapshot.session_id != self.id {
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
        self.store.load(id)
    }
    fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        if session != &self.id {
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
        if session != &self.id {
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
        if snapshot.session_id != self.id {
            return Err(StoreError::InvalidId);
        }
        let adjusted;
        let snapshot = if let Some((root, parent)) = &self.lineage {
            adjusted = {
                let mut value = snapshot.clone();
                value.root_session_id = root.clone();
                value.parent_session_id = Some(parent.clone());
                value
            };
            &adjusted
        } else {
            snapshot
        };
        let mut created = self
            .created
            .lock()
            .map_err(|_| StoreError::Backend("execution store lock poisoned".into()))?;
        if !*created {
            if snapshot.status != SessionStatus::Created {
                return Err(StoreError::InvalidHistory(
                    "first snapshot must be created".into(),
                ));
            }
            self.create_initial(snapshot, None)?;
            *created = true;
            Ok(())
        } else {
            self.store.save(snapshot)
        }
    }
}

impl OwnedStore<'_> {
    pub(super) fn create_initial(
        &self,
        snapshot: &SessionSnapshot,
        generation: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut receipt_failure = None;
        let result = self.store.immediate_transaction(|tx| {
            if let Some(event) = self.inbound
                && let Err(error) = noko_store_sqlite::inbound_receipts::claim_inbound_receipt_in(
                    tx,
                    &event.origin,
                    event.workflow_id.as_str(),
                    &event.receipt,
                    snapshot.session_id.as_str(),
                )
            {
                receipt_failure = Some(match &error {
                    StoreError::InvocationConflict => "INBOUND_RECEIPT_DUPLICATE",
                    StoreError::InvalidId => "INVALID_EXECUTION",
                    StoreError::InvalidLimit { .. } => "INBOUND_RECEIPT_CAPACITY",
                    _ => "INBOUND_RECEIPT_UNAVAILABLE",
                });
                return Err(error);
            }
            if let Some(generation) = generation {
                noko_store_sqlite::attempt_proof::create_claimed_in(
                    tx,
                    snapshot,
                    self.owner,
                    self.name,
                    self.admission,
                    generation,
                )
            } else {
                noko_store_sqlite::session::create_owned_with_admission_in(
                    tx,
                    snapshot,
                    self.owner,
                    self.name,
                    self.admission,
                )
            }?;
            if self.serve_admission {
                tx.connection()
                    .execute(
                        "INSERT INTO workflow_serve_admissions(session_id) VALUES(?1)",
                        params![snapshot.session_id.as_str()],
                    )
                    .map_err(|error| StoreError::Backend(error.to_string()))?;
            }
            Ok(())
        });
        if matches!(result, Err(StoreError::InvocationConflict))
            && self.inbound.is_none()
            && let Ok(mut failure) = self.receipt_error.lock()
        {
            *failure = Some("SESSION_CONFLICT");
        }
        if result.is_err() && self.inbound.is_some() {
            // No initial session committed, so a storage failure is safe to retry.
            if let Ok(mut failure) = self.receipt_error.lock() {
                *failure = Some(receipt_failure.unwrap_or("INBOUND_RECEIPT_UNAVAILABLE"));
            }
        }
        result
    }

    fn save_review(
        &self,
        snapshot: &SessionSnapshot,
        publication: &noko_store_sqlite::session::ReviewPublication<'_>,
    ) -> Result<(), StoreError> {
        if snapshot.session_id != self.id {
            return Err(StoreError::InvalidId);
        }
        let created = self
            .created
            .lock()
            .map_err(|_| StoreError::Backend("execution store lock poisoned".into()))?;
        if !*created {
            return Err(StoreError::InvalidHistory(
                "first snapshot must be created".into(),
            ));
        }
        if let Some((root, parent)) = &self.lineage {
            let mut adjusted = snapshot.clone();
            adjusted.root_session_id = root.clone();
            adjusted.parent_session_id = Some(parent.clone());
            let adjusted_publication = match publication {
                noko_store_sqlite::session::ReviewPublication::Stage { execution, .. } => {
                    noko_store_sqlite::session::ReviewPublication::Stage {
                        snapshot: &adjusted,
                        execution,
                    }
                }
                noko_store_sqlite::session::ReviewPublication::Receipt {
                    execution,
                    receipt,
                    ..
                } => noko_store_sqlite::session::ReviewPublication::Receipt {
                    snapshot: &adjusted,
                    execution,
                    receipt,
                },
            };
            self.store
                .save_review_publication(&adjusted, &adjusted_publication)
        } else {
            self.store.save_review_publication(snapshot, publication)
        }
    }
}

impl noko_session::ReviewPublisher for OwnedStore<'_> {
    fn save_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        self.save_review(
            snapshot,
            &noko_store_sqlite::session::ReviewPublication::Stage {
                snapshot,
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
        self.save_review(
            snapshot,
            &noko_store_sqlite::session::ReviewPublication::Receipt {
                snapshot,
                execution,
                receipt,
            },
        )
    }
}
