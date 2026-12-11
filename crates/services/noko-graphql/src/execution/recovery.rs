//! Recovery admission and execution against the host-owned SQLite store.
use super::*;
use noko_runner::runner::execution::StepExecutionDriver;
use noko_workflow::loop_evidence::{EntryMode, RecoveryLineage};

#[cfg(test)]
#[path = "../../tests/execution_recovery/fanout.rs"]
mod fanout_regression;

#[path = "recovery/interrupted.rs"]
mod interrupted;

#[path = "recovery/descendants.rs"]
mod descendants;

#[path = "recovery/staged.rs"]
mod staged;

#[path = "recovery/store.rs"]
mod store;
#[cfg(test)]
use staged::staged_local_fanout;
use store::RecoveryStore;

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
        self.resume_with_options_controlled(principal, input, Default::default(), controls)
            .await
    }

    /// Resume, optionally acknowledging interrupted branch steps by execution id
    /// so that they run again.
    pub async fn resume_with_options_controlled(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
        options: ResumeSessionOptionsInput,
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
        let load_store = Arc::clone(&self.store);
        let load_id = id.clone();
        let load_owner = principal.id().to_owned();
        let (lock, loaded) = crate::offload::offload(unavailable, move || {
            let loaded = load_store
                .load_owned_snapshot_with_admission(&load_id, &load_owner)
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?;
            Ok((lock, loaded))
        })
        .await?;
        let name = loaded.workflow_name;
        let snapshot = loaded.snapshot;
        let admission = loaded.admission;
        if snapshot.workflow_id.as_str() != input.workflow_id {
            return Err(unavailable());
        }
        // A finished session is reported, never re-executed or rewritten.
        if let Some(answer) = super::terminal::resume_answer(&snapshot) {
            return Ok(answer);
        }
        if snapshot.metadata.get("rielaSession").is_some() {
            return Err(reject(
                "IMPORTED_RIELA_RESUME_UNSUPPORTED",
                "Resuming an imported Riela session is not supported",
            ));
        }
        // A host-bound inbound grant cannot be reconstructed after a restart.
        // Settle a proven undispatched session instead of attempting an unbound reply.
        let (lock, failed) = if snapshot.executions.is_empty()
            && matches!(
                snapshot.status,
                SessionStatus::Created | SessionStatus::Running
            ) {
            let fail_store = Arc::clone(&self.store);
            let fail_id = id.clone();
            let fail_owner = principal.id().to_owned();
            let fail_name = name.clone();
            let (lock, result) = crate::offload::offload(unavailable, move || {
                let result =
                    fail_store.fail_undispatched_inbound(&fail_id, &fail_owner, &fail_name);
                Ok((lock, result))
            })
            .await?;
            (lock, result.ok())
        } else {
            (lock, None)
        };
        if let Some(failed) = failed {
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
        let mut lineage = snapshot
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
        let (mut trusted, instance_digest) = self
            .factory
            .resolve_with_instance_digest(&name, instance)
            .map_err(|_| unavailable())?;
        if validate_source_admission(admission.as_ref(), &trusted).is_err() {
            self.reconcile_replaced_source(&id, principal.id(), &snapshot, &trusted)?;
            return Err(unavailable());
        }
        if trusted.max_loop_iterations == 0 {
            trusted.max_loop_iterations = trusted.definition.effective_loop_limit();
        }
        let instance_binding = launch_overrides::validate_instance_binding(
            instance,
            instance_digest.as_deref(),
            &trusted,
            witness,
            admission.as_ref(),
        )?;
        let launch_overrides =
            launch_overrides::recover(&snapshot.metadata, witness, admission.as_ref())?;
        let artifact_binding = self
            .factory
            .artifact_binding(&trusted)
            .map_err(|_| unavailable())?;
        launch_overrides::validate_artifact_binding(
            artifact_binding.as_ref(),
            witness,
            admission.as_ref(),
        )?;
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
        let limits = noko_runner::runner::execution::CalleeLaunchLimits {
            max_steps,
            max_loop_iterations: loop_config
                .as_ref()
                .and_then(|config| config.get("input"))
                .and_then(serde_json::Value::as_u64),
        };
        let mut expected = json!({
            "definition": trusted.definition.authored(),
            "payloads": trusted.payloads,
            "instance": instance,
            "maxSteps": max_steps,
            "maxLoopIterations": effective_loop_iterations,
        });
        if let Some(binding) = instance_binding {
            expected["instanceBinding"] = binding;
        }
        if let Some(binding) = artifact_binding {
            expected["artifactBinding"] = binding;
        }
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
            supports_live_cross_workflow: self.local_routes,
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
        let external_callees = if let Some(preflight) = &self.external_callee_preflight {
            preflight
                .prepare(principal, &trusted.definition, true)
                .await
                .map_err(|_| unavailable())?
        } else {
            None
        };
        let owner = principal.owner().map_err(|_| unavailable())?;
        let mut driver = self
            .admitted_driver(&validated.workflow, &trusted.payloads, &owner)
            .map_err(|_| unavailable())?;
        let before_override = driver.monitored.clone();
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
        let run_registration = self.run_registration(&before_override, &driver);
        let gather = self.factory.gather_route_witness(&driver);
        let calls = super::launch::calls_workflows(&validated.workflow);
        let claimed_by_dispatch = |step: &noko_workflow::validate::ValidatedStep| {
            super::route_witness::claims_by_dispatch(calls, &driver, step)
        };
        let (staged_fanout, unpinned_allowed) = match running.as_slice() {
            [execution] if self.local_routes => {
                let step = validated
                    .workflow
                    .steps
                    .iter()
                    .find(|step| step.step.id == execution.step_id)
                    .ok_or_else(unavailable)?;
                let claimed = claimed_by_dispatch(step)
                    || matches!(
                        driver.nodes.get(&step.step.node_id),
                        Some(DispatchNode::Projection)
                    )
                    || run_registration.as_ref().is_some_and(|registration| {
                        self.factory.selects_registered_driver(
                            &driver,
                            step,
                            &snapshot,
                            &registration.driver,
                        )
                    });
                let source = staged::Source {
                    claimed,
                    calls,
                    callees: external_callees.is_some() || driver.external_callees().is_some(),
                    gather: gather.is_some(),
                };
                staged::select(&driver, step, &snapshot, execution, &source)?
            }
            _ => (None, false),
        };
        // A running step of a root run that is not a git attempt: the run
        // stopped inside it, or after settling it and before publication.
        let running_step = |execution: &noko_session::StepExecution| {
            validated
                .workflow
                .steps
                .iter()
                .find(|step| step.step.id == execution.step_id)
        };
        let plain_running = staged_fanout.is_none()
            && running.len() == 1
            && snapshot.session_id == snapshot.root_session_id
            && running_step(running[0]).is_some_and(|step| {
                matches!(
                    driver.git_attempt_request(step, &snapshot, &running[0].execution_id),
                    Ok(None)
                )
            });
        let adopt = || -> Result<Option<noko_session::GitAttemptRecord>, ExecutionRejection> {
            Ok(
                if running.is_empty() || staged_fanout.is_some() || plain_running {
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
                },
            )
        };
        // The git refusal names a step that really is a git attempt; any other
        // failure to adopt (a child session, a non-git step) keeps its own error.
        let adopted = adopt().map_err(|error| {
            running
                .first()
                .filter(|execution| {
                    running.len() == 1
                        && staged_fanout.is_none()
                        && running_step(execution).is_some_and(|step| {
                            matches!(
                                driver.git_attempt_request(
                                    step,
                                    &snapshot,
                                    &execution.execution_id
                                ),
                                Ok(Some(_))
                            )
                        })
                })
                .map_or(error, |execution| {
                    interrupted::git_refusal(&snapshot.session_id, execution)
                })
        })?;
        let registration = run_registration.as_ref();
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
                || claimed_by_dispatch(step)
                || registration.is_some_and(|registration| {
                    self.factory.selects_registered_driver(
                        &driver,
                        step,
                        &snapshot,
                        &registration.driver,
                    )
                })
                || gather
                    .as_ref()
                    .is_some_and(|witness| witness.matches(&driver, step))
        }) {
            return Err(unavailable());
        }
        let mut routes = Vec::new();
        for execution in &snapshot.executions {
            if adopted
                .as_ref()
                .is_some_and(|record| record.binding.execution_id == execution.execution_id)
                // An acknowledged interruption may have stopped before its
                // route was recorded; it publishes nothing and is not reused.
                || execution
                    .metadata
                    .get(noko_session::INTERRUPTION_ACKNOWLEDGEMENT_KEY)
                    .is_some()
                // The interrupted attempt of a root run is settled below.
                || (plain_running
                    && execution.status == noko_session::ExecutionStatus::Running
                    && execution.accepted_output.is_none())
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
            let registered = registration.filter(|registration| {
                self.factory.selects_registered_driver(
                    &driver,
                    step,
                    &snapshot,
                    &registration.driver,
                )
            });
            let identity = if projection(step) {
                super::route_witness::PROJECTION_ROUTE_IDENTITY
            } else if registered.is_none()
                && (claimed_by_dispatch(step)
                    || gather
                        .as_ref()
                        .is_some_and(|witness| witness.matches(&driver, step)))
            {
                gather
                    .as_ref()
                    .filter(|witness| witness.matches(&driver, step))
                    .map_or(super::route_witness::DISPATCH_ROUTE_IDENTITY, |witness| {
                        witness.identity.as_str()
                    })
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
        let branch_routes =
            interrupted::branch_routes(&validated.workflow, &driver, gather.as_ref());
        // Last, so that a refused resume changes nothing.
        let mut acknowledged = options
            .acknowledge_interrupted_executions
            .unwrap_or_default();
        let root_step = if plain_running {
            let step = running_step(running[0]).ok_or_else(unavailable)?;
            self.admit_interrupted_root(
                &snapshot,
                step,
                super::route_witness::step_kind(&driver, step),
                super::route_witness::effect_free(&driver, step),
                &mut acknowledged,
            )?
        } else {
            None
        };
        let interrupted = self.admit_interrupted(
            &snapshot,
            principal.id(),
            staged_fanout.as_ref().map(|(execution, ..)| execution),
            acknowledged,
            super::launch::fans_out_externally(&validated.workflow),
        )?;
        let reason_changed = interrupted.reason.is_some() || root_step.is_some();
        if let Some(reason) = interrupted.reason {
            lineage.reason = Some(reason);
        }
        let deferred = interrupted.deferred;
        // The step that stopped is recorded as interrupted and runs again.
        let snapshot = match root_step {
            Some((execution, reason)) => {
                // A Work attempt ends through its own lease and report
                // lifecycle: recovery never settles its step nor fences its claim.
                if admission
                    .as_ref()
                    .is_some_and(noko_store_sqlite::is_work_owned)
                {
                    return Err(unavailable());
                }
                lineage.reason = Some(reason.clone());
                self.store
                    .settle_interrupted_root_step(
                        &snapshot,
                        principal.id(),
                        &execution,
                        &reason,
                        self.clock.now(),
                    )
                    .map_err(|_| unavailable())?
            }
            None => snapshot,
        };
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
        } else if let Some((execution, _, _, _)) = &staged_fanout
            && unpinned_allowed
            && self
                .store
                .reclaim_unpinned_local_call(
                    &snapshot,
                    principal.id(),
                    &name,
                    admission.as_ref(),
                    &generation,
                    execution,
                )
                .map_err(|_| unavailable())?
        {
            // The runner admits and pins the wave under this new claim.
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
        } else if admission
            .as_ref()
            .is_some_and(noko_store_sqlite::is_work_owned)
        {
            // A Work attempt ends through its own lease and report lifecycle.
            noko_store_sqlite::attempt_proof::claim(
                &self.store,
                &snapshot,
                principal.id(),
                &name,
                admission.as_ref(),
                &generation,
            )
            .map_err(|_| unavailable())?;
        } else {
            // The exclusive execution lock proves that the process which held
            // the previous generation is gone.
            self.store
                .claim_orphaned(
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
        let direct_driver = run_registration.clone();
        let local_routes = self.local_routes;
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
                    supports_live_cross_workflow: local_routes,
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
                    branch_routes: &branch_routes,
                    reason_changed,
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
                if staged_fanout.is_none()
                    && snapshot.recovery_lineage.as_ref().is_none_or(|stored| {
                        reason_changed && stored.reason != recovery_store.lineage.reason
                    })
                {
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
                    external_callees: external_callees.as_deref(),
                    registration: direct_driver.as_deref(),
                    gather: gather.as_ref(),
                    fanout_cap: launch_overrides
                        .as_ref()
                        .and_then(|o| o.max_concurrency)
                        .map(|n| n as usize),
                    factory: factory.as_ref(),
                    store: &store,
                    owner: &owner,
                    limits,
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
            if store
                .load(&id)
                .is_ok_and(|snapshot| snapshot.status.is_terminal())
            {
                factory.complete_session(&id);
            }
            let _ = completion_tx.send(true);
            result
        });
        let snapshot = task
            .await
            .map_err(|_| unavailable())?
            .map_err(|error| match error {
                noko_runner::runner::execution::SequentialRunError::ImportedRielaResumeUnsupported => {
                    reject("IMPORTED_RIELA_RESUME_UNSUPPORTED", "Resuming an imported Riela session is not supported")
                }
                noko_runner::runner::execution::SequentialRunError::ExternalCalleeDrift => {
                    reject("EXTERNAL_CALLEE_DRIFT", "external callee drift")
                }
                _ => deferred.unwrap_or_else(unavailable),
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
