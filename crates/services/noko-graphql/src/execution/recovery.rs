//! Recovery admission and execution against the host-owned SQLite store.
use super::*;
use noko_workflow::loop_evidence::{EntryMode, RecoveryLineage};

struct RecoveryStore<'a> {
    store: &'a SqliteStore,
    id: &'a SessionId,
    owner: &'a str,
    name: &'a str,
    metadata: &'a serde_json::Value,
    admission: Option<&'a serde_json::Value>,
    lineage: RecoveryLineage,
}
impl SessionStore for RecoveryStore<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        if id != self.id {
            return Err(StoreError::InvalidId);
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
                "_nokoStallOverrideVersion",
            ]
            .into_iter()
            .any(|key| snapshot.metadata.get(key) != self.metadata.get(key))
        {
            return Err(StoreError::InvalidHistory(
                "execution admission changed before recovery".into(),
            ));
        }
        if snapshot.recovery_lineage.is_none() {
            snapshot.recovery_lineage = Some(self.lineage.clone());
        }
        Ok(snapshot)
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

impl SqliteExecutionProvider {
    pub(super) async fn resume_owned(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        if input.manager_session_id.is_some() {
            return Err(reject(
                "UNSUPPORTED_OVERRIDE",
                "Resume options are not supported",
            ));
        }
        let id = SessionId::new(&input.session_id).map_err(|_| unavailable())?;
        let lock = self.acquire_lock(id.as_str()).await?;
        let loaded = self
            .store
            .load_owned_snapshot_with_admission(&id, &principal.id)
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        let name = loaded.workflow_name;
        let snapshot = loaded.snapshot;
        let admission = loaded.admission;
        if snapshot.workflow_id.as_str() != input.workflow_id
            || !matches!(
                snapshot.status,
                SessionStatus::Running | SessionStatus::Suspended
            )
        {
            return Err(unavailable());
        }
        let lineage = snapshot
            .recovery_lineage
            .clone()
            .unwrap_or_else(|| RecoveryLineage {
                entry_mode: EntryMode::Resume,
                source_session_id: Some(snapshot.session_id.as_str().into()),
                source_step_id: snapshot
                    .current_step_id
                    .as_ref()
                    .map(|id| id.as_str().into()),
                source_step_execution_id: None,
                parent_session_id: snapshot
                    .parent_session_id
                    .as_ref()
                    .map(|id| id.as_str().into()),
                child_session_ids: Vec::new(),
                reason: None,
                input_reuse_policy: "reuse".into(),
                preserved_failure_evidence_refs: Vec::new(),
                root_session_id: Some(snapshot.root_session_id.as_str().into()),
                attempt_number: None,
            });
        let witness = snapshot
            .metadata
            .get("_nokoRecoveryWitness")
            .ok_or_else(unavailable)?;
        match (
            snapshot.metadata.get("_nokoStallOverrideVersion"),
            witness.get("stallRecovery"),
        ) {
            (None, None) => {}
            (Some(version), Some(_)) if version.as_u64() == Some(1) => {}
            _ => return Err(unavailable()),
        }
        let instance = match witness.get("instance") {
            Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(s)) => Some(s.as_str()),
            _ => return Err(unavailable()),
        };
        let max_steps = match witness.get("maxSteps") {
            Some(serde_json::Value::Null) => None,
            Some(value) => Some(value.as_u64().filter(|v| *v > 0).ok_or_else(unavailable)?),
            None => return Err(unavailable()),
        };
        let stall_recovery: Option<noko_workflow::model::StallRecoveryPolicy> = witness
            .get("stallRecovery")
            .map(|value| {
                value
                    .get("input")
                    .cloned()
                    .ok_or_else(unavailable)
                    .and_then(|input| serde_json::from_value(input).map_err(|_| unavailable()))
            })
            .transpose()?;
        let trusted = self
            .factory
            .resolve(&name, instance)
            .map_err(|_| unavailable())?;
        let (effective_loop_iterations, loop_config) = recover_loop_iterations(
            &snapshot.metadata,
            witness,
            trusted.max_loop_iterations,
            max_steps,
            admission.as_ref(),
        )?;
        let mut expected = json!({
            "definition": trusted.definition.authored(),
            "payloads": trusted.payloads,
            "instance": instance,
            "maxSteps": max_steps,
            "maxLoopIterations": effective_loop_iterations,
        });
        if let Some(config) = loop_config {
            expected["loopOverride"] = config;
        }
        if self.local_routes {
            expected["localRoutes"] = json!(true);
        }
        let context = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let request = PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: false,
            resume: true,
            rerun: false,
            max_steps,
            max_loop_iterations: effective_loop_iterations,
            stall_recovery: stall_recovery.as_ref(),
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let validated = runner
            .prepare(request, &context)
            .map_err(|_| unavailable())?;
        if validated.workflow.definition.authored().id.as_str() != input.workflow_id
            || trusted.name != name
            || witness.get("definition") != expected.get("definition")
            || witness.get("payloads") != expected.get("payloads")
        {
            return Err(unavailable());
        }
        let mut driver = self
            .admitted_driver(&validated.workflow, &trusted.payloads)
            .map_err(|_| unavailable())?;
        if let Some(policy) = &stall_recovery {
            let effective = self
                .override_driver(&validated.workflow, &mut driver, &trusted.payloads, policy)
                .map_err(|_| unavailable())?;
            expected["stallRecovery"] = json!({"input": policy, "effective": effective});
        }
        if *witness != expected || trusted.name != name {
            return Err(unavailable());
        }
        let cancel = CancellationToken::new();
        let (completion_tx, completion) = watch::channel(false);
        {
            let mut runs = self.runs.lock().map_err(|_| unavailable())?;
            if runs.contains_key(&input.session_id) {
                return Err(unavailable());
            }
            runs.insert(
                input.session_id.clone(),
                LiveRun {
                    owner: principal.id.clone(),
                    workflow: input.workflow_id.clone(),
                    cancel: cancel.clone(),
                    completion,
                },
            );
        }
        let guard = LiveGuard {
            runs: self.runs.clone(),
            id: input.session_id.clone(),
        };
        let store = self.store.clone();
        let clock = self.clock.clone();
        let owner = principal.id.clone();
        let task = tokio::spawn(async move {
            let _lock = lock;
            let _guard = guard;
            let context = ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            };
            let request = PreflightRequest {
                definition: trusted.definition,
                payloads: &trusted.payloads,
                fresh: false,
                resume: true,
                rerun: false,
                max_steps,
                max_loop_iterations: effective_loop_iterations,
                stall_recovery: stall_recovery.as_ref(),
                supports_live_cross_workflow: false,
            };
            let recovery_store = RecoveryStore {
                store: &store,
                id: &id,
                owner: &owner,
                name: &name,
                metadata: &snapshot.metadata,
                admission: admission.as_ref(),
                lineage,
            };
            let runtime = SequentialRun {
                store: &recovery_store,
                clock,
                driver: &driver,
                observers: &[],
                cancel,
            };
            let result = runner
                .run_sequential_published(request, &context, id.clone(), &runtime, &recovery_store)
                .await;
            let _ = completion_tx.send(true);
            result
        });
        let snapshot = task
            .await
            .map_err(|_| unavailable())?
            .map_err(|_| unavailable())?;
        let status = match snapshot.status {
            SessionStatus::Completed => "completed",
            SessionStatus::Failed => "failed",
            SessionStatus::Cancelled => "cancelled",
            _ => "running",
        };
        let lineage = snapshot.recovery_lineage.as_ref().ok_or_else(unavailable)?;
        let entry_mode = match lineage.entry_mode {
            EntryMode::Run => "run",
            EntryMode::Resume => "resume",
            EntryMode::Rerun => "rerun",
            EntryMode::Retry => "retry",
            EntryMode::Replay => "replay",
        };
        Ok(SessionMutationPayload {
            result: ControlPlaneResult {
                accepted: true,
                status: "found".into(),
                diagnostics: vec![],
            },
            session_id: Some(input.session_id),
            status: Some(status.into()),
            lineage: Some(SessionLineage {
                session_id: snapshot.session_id.as_str().into(),
                parent_session_id: snapshot.parent_session_id.map(|id| id.as_str().into()),
                root_session_id: snapshot.root_session_id.as_str().into(),
                entry_mode: entry_mode.into(),
                source_step_id: lineage.source_step_id.clone(),
            }),
        })
    }
}
