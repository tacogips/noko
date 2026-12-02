//! Recovery admission and execution against the host-owned SQLite store.
use super::*;
use noko_runner::runner::execution::StepExecutionDriver;
use noko_workflow::loop_evidence::{EntryMode, RecoveryLineage};

// Reclaim pinned waves before the runner checks their external callee pins.
fn staged_local_fanout(
    publication: noko_runner::runner::execution::StepPublication,
    execution: &noko_session::ExecutionId,
) -> Option<(
    noko_session::ExecutionId,
    String,
    noko_workflow::model::StepId,
    Option<noko_workflow::model::StepId>,
)> {
    publication.fanout.and_then(|fanout| {
        fanout.declaration.group_id.map(|group| {
            (
                execution.clone(),
                group,
                fanout.target_step_id,
                publication.route.next_step_id,
            )
        })
    })
}

#[cfg(test)]
#[path = "../../tests/execution_recovery/fanout.rs"]
mod fanout_regression;

struct RecoveryStore<'a> {
    store: &'a SqliteStore,
    id: &'a SessionId,
    owner: &'a str,
    name: &'a str,
    metadata: &'a serde_json::Value,
    admission: Option<&'a serde_json::Value>,
    lineage: RecoveryLineage,
    adopted: Option<&'a noko_session::GitAttemptRecord>,
    generation: &'a str,
    child_route: Option<&'a str>,
    staged_fanout: Option<(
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
            let child =
                self.store
                    .load_claimed_local_child(self.id, self.owner, self.generation, id)?;
            let executions: Vec<_> = child
                .executions
                .iter()
                .map(|entry| entry.execution_id.clone())
                .collect();
            if !executions.is_empty()
                && !self.store.direct_route_history_matches(
                    id,
                    self.owner,
                    &executions,
                    self.child_route.ok_or(StoreError::InvocationConflict)?,
                )?
            {
                return Err(StoreError::InvocationConflict);
            }
            return Ok(child);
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
            ]
            .into_iter()
            .any(|key| snapshot.metadata.get(key) != self.metadata.get(key))
        {
            return Err(StoreError::InvalidHistory(
                "execution admission changed before recovery".into(),
            ));
        }
        // The pinned wave must retain its captured snapshot until publication.
        // Once publication advances to the join, attach lineage under the same
        // generation before the runner can make another claimed transition.
        if snapshot.recovery_lineage.is_none()
            && self.staged_fanout.is_some_and(|(execution, join)| {
                snapshot.current_step_id.as_ref() == Some(join)
                    && snapshot.executions.iter().any(|entry| {
                        &entry.execution_id == execution
                            && entry.status == noko_session::ExecutionStatus::Completed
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

impl SqliteExecutionProvider {
    pub(super) async fn resume_owned(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_controlled(principal, input, LaunchControls::default())
            .await
    }

    /// Resume with host-provided cancellation and session notification controls.
    pub async fn resume_controlled(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
        controls: LaunchControls,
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
            .load_owned_snapshot_with_admission(&id, principal.id())
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        let name = loaded.workflow_name;
        let snapshot = loaded.snapshot;
        let admission = loaded.admission;
        if snapshot.workflow_id.as_str() != input.workflow_id {
            return Err(unavailable());
        }
        // A host-bound inbound grant cannot be reconstructed after a restart.
        // Settle a proven undispatched session instead of attempting an unbound reply.
        if snapshot.executions.is_empty()
            && matches!(
                snapshot.status,
                SessionStatus::Created | SessionStatus::Running
            )
            && let Ok(failed) = self
                .store
                .fail_undispatched_inbound(&id, principal.id(), &name)
        {
            return Ok(SessionMutationPayload {
                result: ControlPlaneResult {
                    accepted: true,
                    status: "found".into(),
                    diagnostics: vec![],
                },
                session_id: Some(input.session_id),
                status: Some("failed".into()),
                lineage: Some(SessionLineage {
                    session_id: failed.session_id.as_str().into(),
                    parent_session_id: failed.parent_session_id.map(|id| id.as_str().into()),
                    root_session_id: failed.root_session_id.as_str().into(),
                    entry_mode: "resume".into(),
                    source_step_id: failed.current_step_id.map(|id| id.as_str().into()),
                }),
            });
        }
        if !matches!(
            snapshot.status,
            SessionStatus::Running | SessionStatus::Suspended
        ) {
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
        let mut trusted = self
            .factory
            .resolve(&name, instance)
            .map_err(|_| unavailable())?;
        if validate_source_admission(admission.as_ref(), &trusted).is_err() {
            self.reconcile_replaced_source(&id, principal.id(), &snapshot, &trusted)?;
            return Err(unavailable());
        }
        let launch_overrides =
            launch_overrides::recover(&snapshot.metadata, witness, admission.as_ref())?;
        if let Some(overrides) = &launch_overrides {
            trusted.payloads = overrides
                .apply_payloads(&trusted.payloads)
                .map_err(|_| unavailable())?;
        }
        let (effective_loop_iterations, loop_config) = recover_loop_iterations(
            &snapshot.metadata,
            witness,
            trusted.max_loop_iterations,
            max_steps,
            admission.as_ref(),
        )?;
        let default_timeout_ms =
            recover_default_timeout(&snapshot.metadata, witness, admission.as_ref())?;
        let mut expected = json!({
            "definition": trusted.definition.authored(),
            "payloads": trusted.payloads,
            "instance": instance,
            "maxSteps": max_steps,
            "maxLoopIterations": effective_loop_iterations,
        });
        if let Some(overrides) = &launch_overrides {
            expected["launchOverrides"] = overrides.to_json();
        }
        if admission
            .as_ref()
            .and_then(|v| v.get("version"))
            .and_then(|v| v.as_u64())
            .is_some_and(|version| matches!(version, 2 | 3))
        {
            expected["defaultTimeoutMs"] = json!(default_timeout_ms);
        }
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
        let owner = principal.owner().map_err(|_| unavailable())?;
        let mut driver = self
            .admitted_driver(&validated.workflow, &trusted.payloads, &owner)
            .map_err(|_| unavailable())?;
        if let Some(policy) = &stall_recovery {
            let effective = self
                .override_driver(&validated.workflow, &mut driver, &trusted.payloads, policy)
                .map_err(|_| unavailable())?;
            expected["stallRecovery"] = json!({"input": policy, "effective": effective});
        }
        noko_runner::runner::execution::validate_timeout_routes(
            &validated.workflow,
            serde_json::to_value(&trusted.payloads).ok().as_ref(),
            default_timeout_ms,
            &driver,
        )
        .map_err(|_| unavailable())?;
        if *witness != expected || trusted.name != name {
            return Err(unavailable());
        }
        // A single legacy Commit can be adopted only after the trusted driver
        // reconstructs its exact operation and capability from the pinned source.
        let running: Vec<_> = snapshot
            .executions
            .iter()
            .filter(|entry| entry.status == noko_session::ExecutionStatus::Running)
            .collect();
        let gather = self.factory.gather_route_witness(&driver);
        let staged_fanout = if running.len() == 1 && self.local_routes {
            let execution = running[0];
            let step = validated
                .workflow
                .steps
                .iter()
                .find(|step| step.step.id == execution.step_id)
                .ok_or_else(unavailable)?;
            if execution.accepted_output.is_some()
                && execution.pending_route_publication().is_some()
            {
                let publication = driver
                    .publish_step(step, &snapshot, execution)
                    .map_err(|_| unavailable())?;
                let registered_external = publication
                    .fanout
                    .as_ref()
                    .is_some_and(|fanout| fanout.external.is_some())
                    && driver.external_callees().is_some()
                    && self.direct_driver.as_ref().is_some_and(|registration| {
                        self.factory.selects_registered_driver(
                            &driver,
                            step,
                            &snapshot,
                            &registration.driver,
                        )
                    });
                if gather.is_some() || registered_external {
                    staged_local_fanout(publication, &execution.execution_id)
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };
        let adopted = if running.is_empty() || staged_fanout.is_some() {
            None
        } else {
            if running.len() != 1
                || admission
                    .as_ref()
                    .and_then(|v| v.get("version"))
                    .and_then(|v| v.as_u64())
                    != Some(3)
                || snapshot.session_id != snapshot.root_session_id
                || snapshot.parent_session_id.is_some()
                || snapshot.recovery_lineage.is_some()
            {
                return Err(unavailable());
            }
            let execution = running[0];
            let step = validated
                .workflow
                .steps
                .iter()
                .find(|step| step.step.id == execution.step_id)
                .ok_or_else(unavailable)?;
            if snapshot.current_step_id.as_ref() != Some(&execution.step_id) {
                return Err(unavailable());
            }
            let request = driver
                .git_attempt_request(step, &snapshot, &execution.execution_id)
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?;
            if request.route != noko_session::GitRoute::Commit
                || request.session_id != id
                || request.execution_id != execution.execution_id
                || request.workflow_id != snapshot.workflow_id.as_str()
                || request.step_id != execution.step_id.as_str()
                || request.node_id != execution.node_id.as_str()
            {
                return Err(unavailable());
            }
            Some(
                self.store
                    .git_attempt_for_reentry(&request, principal.id())
                    .map_err(|_| unavailable())?,
            )
        };
        let registration = self.direct_driver.as_ref();
        let projection = |step: &noko_workflow::validate::ValidatedStep| {
            matches!(
                driver.nodes.get(&step.step.node_id),
                Some(DispatchNode::Projection)
            )
        };
        if !validated.workflow.steps.iter().all(|step| {
            adopted
                .as_ref()
                .is_some_and(|record| record.binding.step_id == step.step.id.as_str())
                || projection(step)
                || registration.is_some_and(|registration| {
                    self.factory.selects_registered_driver(
                        &driver,
                        step,
                        &snapshot,
                        &registration.driver,
                    )
                })
                || (staged_fanout.is_some()
                    && gather
                        .as_ref()
                        .is_some_and(|witness| witness.matches(&driver, step)))
        }) {
            return Err(unavailable());
        }
        let mut routes = Vec::new();
        for execution in &snapshot.executions {
            if adopted
                .as_ref()
                .is_some_and(|record| record.binding.execution_id == execution.execution_id)
            {
                continue;
            }
            let step = validated
                .workflow
                .steps
                .iter()
                .find(|step| {
                    step.step.id == execution.step_id && step.step.node_id == execution.node_id
                })
                .ok_or_else(unavailable)?;
            let identity = if projection(step) {
                super::route_witness::PROJECTION_ROUTE_IDENTITY
            } else {
                &registration.ok_or_else(unavailable)?.identity
            };
            routes.push((&execution.execution_id, identity));
        }
        if snapshot.executions.is_empty()
            || !launch_overrides::route_history_matches(
                &self.store,
                &snapshot,
                principal.id(),
                &routes,
            )
            .map_err(|_| unavailable())?
        {
            return Err(unavailable());
        }
        let generation = uuid::Uuid::new_v4().to_string();
        if let Some(record) = &adopted {
            self.store
                .immediate_transaction(|tx| {
                    noko_store_sqlite::git_lineage::adopt_recovery(
                        tx,
                        record,
                        &snapshot,
                        principal.id(),
                        &name,
                        admission.as_ref(),
                        &generation,
                    )
                    .map_err(|_| StoreError::InvocationConflict)
                })
                .map_err(|_| unavailable())?;
        } else if let Some((execution, group, entry, join)) = &staged_fanout {
            let wave = self
                .store
                .reclaim_pinned_local_fanout(
                    &snapshot,
                    principal.id(),
                    &name,
                    admission.as_ref(),
                    &generation,
                    execution,
                    group,
                )
                .map_err(|_| unavailable())?;
            if wave.entry != *entry || Some(&wave.join) != join.as_ref() {
                let _ = noko_store_sqlite::attempt_proof::release_reserved(
                    &self.store,
                    &id,
                    principal.id(),
                    &generation,
                );
                return Err(unavailable());
            }
        } else {
            noko_store_sqlite::attempt_proof::claim(
                &self.store,
                &snapshot,
                principal.id(),
                &name,
                admission.as_ref(),
                &generation,
            )
            .map_err(|_| unavailable())?;
        }
        let cancel = controls
            .cancel
            .map_or_else(CancellationToken::new, |p| p.child_token());
        let (completion_tx, completion) = watch::channel(false);
        {
            let mut runs = match self.runs.lock() {
                Ok(runs) => runs,
                Err(_) => {
                    let _ = noko_store_sqlite::attempt_proof::release_reserved(
                        &self.store,
                        &id,
                        principal.id(),
                        &generation,
                    );
                    return Err(unavailable());
                }
            };
            if runs.contains_key(&input.session_id) {
                let _ = noko_store_sqlite::attempt_proof::release_reserved(
                    &self.store,
                    &id,
                    principal.id(),
                    &generation,
                );
                return Err(unavailable());
            }
            runs.insert(
                input.session_id.clone(),
                LiveRun {
                    owner: principal.id().to_owned(),
                    workflow: input.workflow_id.clone(),
                    cancel: cancel.clone(),
                    completion,
                },
            );
        }
        if let Some(sender) = controls.session_started {
            let _ = sender.send(input.session_id.clone());
        }
        let guard = LiveGuard {
            runs: self.runs.clone(),
            id: input.session_id.clone(),
        };
        let store = self.store.clone();
        let clock = self.clock.clone();
        let owner = principal.id().to_owned();
        let direct_driver = self.direct_driver.clone();
        let factory = self.factory.clone();
        let task = tokio::spawn(async move {
            let _lock = lock;
            let _guard = guard;
            let result = async {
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
                    adopted: adopted.as_ref(),
                    generation: &generation,
                    staged_fanout: staged_fanout.as_ref().and_then(|(execution, _, _, join)| {
                        join.as_ref().map(|join| (execution, join))
                    }),
                    child_route: direct_driver
                        .as_ref()
                        .map(|registration| registration.identity.as_str()),
                };
                let claim = noko_store_sqlite::attempt_proof::ClaimedStore::bind(
                    &store,
                    &snapshot,
                    &owner,
                    &generation,
                )
                .inspect_err(|_| {
                    let _ = noko_store_sqlite::attempt_proof::release_reserved(
                        &store,
                        &id,
                        &owner,
                        &generation,
                    );
                })?;
                if snapshot.recovery_lineage.is_none() && staged_fanout.is_none() {
                    let mut next = snapshot.clone();
                    next.recovery_lineage = Some(recovery_store.lineage.clone());
                    noko_session::ClaimedSessionStore::save_claimed(&claim, &snapshot, &next)
                        .inspect_err(|_| {
                            let _ = noko_store_sqlite::attempt_proof::release_reserved(
                                &store,
                                &id,
                                &owner,
                                &generation,
                            );
                        })?;
                }
                let witness_driver = super::route_witness::WitnessDriver {
                    driver: &driver,
                    registration: direct_driver.as_deref(),
                    gather: gather.as_ref(),
                    fanout_cap: launch_overrides
                        .as_ref()
                        .and_then(|o| o.max_concurrency)
                        .map(|n| n as usize),
                    factory: factory.as_ref(),
                    store: &store,
                    owner: &owner,
                };
                let runtime = SequentialRun {
                    default_step_timeout_ms: default_timeout_ms,
                    store: &recovery_store,
                    clock,
                    driver: &witness_driver,
                    observers: &[],
                    cancel,
                };
                runner
                    .run_sequential_claimed(
                        request,
                        &context,
                        id.clone(),
                        &runtime,
                        &recovery_store,
                        &claim,
                    )
                    .await
            }
            .await;
            let _ = completion_tx.send(true);
            result
        });
        let snapshot = task
            .await
            .map_err(|_| unavailable())?
            .map_err(|error| match error {
                noko_runner::runner::execution::SequentialRunError::ExternalCalleeDrift => {
                    reject("EXTERNAL_CALLEE_DRIFT", "external callee drift")
                }
                _ => unavailable(),
            })?;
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

#[path = "recovery/reconcile.rs"]
mod reconcile;

#[cfg(test)]
#[path = "recovery_tests.rs"]
mod tests;
