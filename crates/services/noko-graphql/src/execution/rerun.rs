//! Owner-bound ordinary rerun admission and execution.
use super::*;
use noko_runner::runner::execution::StepExecutionDriver;
use noko_runner::runner::rerun::{history, reachable_steps};
use noko_session::{ExecutionStatus, MessageLifecycleStatus, RerunCommit};
use noko_workflow::{
    loop_evidence::{EntryMode, RecoveryLineage},
    model::{StepId, TransitionTarget},
};

fn rerun_history_error(error: StoreError) -> ExecutionRejection {
    match error {
        StoreError::InvalidHistory(_) => reject(
            "RERUN_HISTORY_UNVERIFIABLE",
            "Rerun history cannot be verified",
        ),
        _ => unavailable(),
    }
}

impl SqliteExecutionProvider {
    /// Run a rerun admitted by the long-lived serve host.
    pub async fn rerun_for_serve(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.rerun_owned(principal, input, options, true, None)
            .await
    }

    /// Launch a fenced serve monitor successor with a redacted handover.
    pub async fn rerun_for_monitor(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        epoch: i64,
        handover: String,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        if !principal.locally_trusted() {
            return Err(unavailable());
        }
        self.rerun_owned(
            principal,
            input,
            RerunSessionOptionsInput::default(),
            true,
            Some((epoch, handover)),
        )
        .await
    }

    pub(super) async fn rerun_owned(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
        serve_admission: bool,
        monitor: Option<(i64, String)>,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let source_id = SessionId::new(&input.session_id).map_err(|_| unavailable())?;
        let source_lock = self.acquire_lock(source_id.as_str()).await?;
        let load_store = Arc::clone(&self.store);
        let load_id = source_id.clone();
        let load_owner = principal.id().to_owned();
        let (source_lock, loaded) = crate::offload::offload(unavailable, move || {
            let loaded = load_store
                .load_owned_snapshot_with_admission(&load_id, &load_owner)
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?;
            Ok((source_lock, loaded))
        })
        .await?;
        let name = loaded.workflow_name;
        let source = loaded.snapshot;
        let admission = loaded.admission;
        if source.workflow_id.as_str() != input.workflow_id {
            return Err(unavailable());
        }
        let witness = source
            .metadata
            .get("_nokoRecoveryWitness")
            .ok_or_else(unavailable)?;
        match (
            source.metadata.get("_nokoStallOverrideVersion"),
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
        let source_max_steps = match witness.get("maxSteps") {
            Some(serde_json::Value::Null) => None,
            Some(v) => Some(v.as_u64().filter(|v| *v > 0).ok_or_else(unavailable)?),
            None => return Err(unavailable()),
        };
        let stall: Option<noko_workflow::model::StallRecoveryPolicy> = witness
            .get("stallRecovery")
            .map(|value| {
                value
                    .get("input")
                    .cloned()
                    .ok_or_else(unavailable)
                    .and_then(|v| serde_json::from_value(v).map_err(|_| unavailable()))
            })
            .transpose()?;
        let mut trusted = self
            .factory
            .resolve(&name, instance)
            .map_err(|_| unavailable())?;
        validate_source_admission(admission.as_ref(), &trusted)?;
        if trusted.max_loop_iterations == 0 {
            trusted.max_loop_iterations = trusted.definition.effective_loop_limit();
        }
        let launch_overrides =
            launch_overrides::recover(&source.metadata, witness, admission.as_ref())?;
        if let Some(overrides) = &launch_overrides {
            trusted.payloads = overrides
                .apply_payloads(&trusted.payloads)
                .map_err(|_| unavailable())?;
        }
        let (effective_loop_iterations, loop_config) = recover_loop_iterations(
            &source.metadata,
            witness,
            trusted.max_loop_iterations,
            source_max_steps,
            admission.as_ref(),
        )?;
        let default_timeout_ms =
            recover_default_timeout(&source.metadata, witness, admission.as_ref())?;
        let loop_override = loop_config
            .as_ref()
            .and_then(|config| config.get("input"))
            .and_then(serde_json::Value::as_u64);
        if default_timeout_ms.is_some()
            && admission
                .as_ref()
                .and_then(|value| value.get("version"))
                .and_then(serde_json::Value::as_u64)
                .is_some_and(|version| matches!(version, 2 | 3))
        {
            return Err(reject(
                "RERUN_TIMEOUT_UNSAFE",
                "Rerun is unavailable for this session because its defaultTimeoutMs lacks a durable worker shutdown proof",
            ));
        }
        let mut expected = json!({"definition":trusted.definition.authored(), "payloads":trusted.payloads,
            "instance":instance, "maxSteps":source_max_steps, "maxLoopIterations":effective_loop_iterations});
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
        let request = || PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: false,
            resume: false,
            rerun: true,
            max_steps: source_max_steps,
            max_loop_iterations: effective_loop_iterations,
            stall_recovery: stall.as_ref(),
            supports_live_cross_workflow: self.local_routes,
        };
        let runner = WorkflowRunner::default();
        let validated = runner
            .prepare(request(), &context)
            .map_err(|_| unavailable())?;
        if trusted.name != name
            || validated.workflow.definition.authored().id != source.workflow_id
            || witness.get("definition") != expected.get("definition")
            || witness.get("payloads") != expected.get("payloads")
            || validated.workflow.definition.transitions().iter().any(|t| {
                !matches!(
                    t.target,
                    TransitionTarget::Local { .. }
                        | TransitionTarget::Fanout { .. }
                        | TransitionTarget::CrossWorkflow {
                            entry_step_id: Some(_),
                            resume_step_id: Some(_),
                            ..
                        }
                )
            })
        {
            return Err(unavailable());
        }
        let target = StepId::new(&input.step_id).map_err(|_| unavailable())?;
        let reachable = reachable_steps(&validated.workflow, &target).ok_or_else(unavailable)?;
        let owner = principal.owner().map_err(|_| unavailable())?;
        let mut driver = self
            .admitted_driver(&validated.workflow, &trusted.payloads, &owner)
            .map_err(|_| unavailable())?;
        let before_override = driver.monitored.clone();
        if let Some(policy) = &stall {
            let effective = self
                .override_driver(&validated.workflow, &mut driver, &trusted.payloads, policy)
                .map_err(|_| unavailable())?;
            expected["stallRecovery"] = json!({"input":policy, "effective":effective});
        }
        noko_runner::runner::execution::validate_timeout_routes(
            &validated.workflow,
            serde_json::to_value(&trusted.payloads).ok().as_ref(),
            default_timeout_ms,
            &driver,
        )
        .map_err(|_| unavailable())?;
        if *witness != expected {
            return Err(unavailable());
        }
        // A rerun calls its targets again, as Riela does, so the whole callee
        // graph is admitted before the destination session exists.
        let calls = calls_workflows(&validated.workflow);
        let resolves_callees = calls || fans_out_externally(&validated.workflow);
        let external_callees = match &self.external_callee_preflight {
            Some(preflight) if resolves_callees => {
                preflight
                    .prepare(principal, &trusted.definition, false)
                    .await?
            }
            _ => None,
        };
        if resolves_callees {
            admit_callees(
                &runner,
                &validated.workflow,
                external_callees
                    .as_deref()
                    .or_else(|| driver.external_callees()),
                default_timeout_ms,
            )?;
        }
        let gather = self.factory.gather_route_witness(&driver);
        let mut messages = Vec::new();
        if let Some(index) = source.executions.iter().rposition(|e| e.step_id == target) {
            let execution = &source.executions[index];
            let ids = match history::recorded_ids(&execution.input_snapshot) {
                Some(ids) => ids,
                None if !source.messages.iter().any(|m| m.to_step_id == target) => Vec::new(),
                None => return Err(unavailable()),
            };
            if !ids.is_empty() {
                let target_messages =
                    history::carried_inbox(&source, index).ok_or_else(unavailable)?;
                let cut = target_messages
                    .last()
                    .ok_or_else(unavailable)?
                    .created_order;
                messages = source
                    .messages
                    .iter()
                    .filter(|m| {
                        m.created_order <= cut
                            && reachable.contains(&m.to_step_id)
                            && (m.to_step_id != target || target_messages.contains(m))
                            && m.lifecycle_status == MessageLifecycleStatus::Delivered
                            && source.executions[..index].iter().any(|e| {
                                e.execution_id == m.source_step_execution_id
                                    && e.status == ExecutionStatus::Completed
                                    && e.accepted_output.is_some()
                                    && e.imported_from().is_none()
                            })
                    })
                    .cloned()
                    .collect();
                if target_messages.iter().any(|m| !messages.contains(m)) {
                    return Err(unavailable());
                }
            }
        }
        let max_steps = options
            .max_steps
            .map(|n| {
                u64::try_from(n)
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| reject("INVALID_EXECUTION", "maxSteps must be positive"))
            })
            .transpose()?
            .or(source_max_steps);
        let mut destination_admission = admission.clone();
        if options.max_steps.is_some() {
            let dest = destination_admission
                .as_mut()
                .and_then(|v| v.as_object_mut())
                .ok_or_else(unavailable)?;
            dest.insert("maxSteps".into(), json!(max_steps));
        }
        let preserve_history = options.preserve_history.unwrap_or(false);
        let destination_id =
            SessionId::new(uuid::Uuid::new_v4().to_string()).map_err(|_| unavailable())?;
        let destination_lock = self.acquire_lock(destination_id.as_str()).await?;
        let now = self.clock.now();
        let family_root = if source.parent_session_id.is_some() {
            source.root_session_id.clone()
        } else {
            destination_id.clone()
        };
        let recovery_root = source
            .recovery_lineage
            .as_ref()
            .and_then(|r| r.root_session_id.clone())
            .unwrap_or_else(|| source.session_id.as_str().to_owned());
        let lineage = RecoveryLineage {
            entry_mode: EntryMode::Rerun,
            source_session_id: Some(source_id.as_str().into()),
            source_step_id: Some(target.as_str().into()),
            source_step_execution_id: source
                .executions
                .iter()
                .rev()
                .find(|e| e.step_id == target)
                .map(|e| e.execution_id.as_str().into()),
            parent_session_id: Some(source_id.as_str().into()),
            child_session_ids: vec![destination_id.as_str().into()],
            reason: Some(format!("rerun from step {target}")),
            input_reuse_policy: "source-session".into(),
            preserved_failure_evidence_refs: Vec::new(),
            root_session_id: Some(recovery_root),
            attempt_number: Some(
                source
                    .recovery_lineage
                    .as_ref()
                    .and_then(|r| r.attempt_number)
                    .unwrap_or(1)
                    .saturating_add(1),
            ),
        };
        let review =
            history::review_replay(self.store.as_ref(), &source, &validated.workflow, &target)
                .map_err(|_| unavailable())?;
        let mut variables = source.variables.clone();
        let mut metadata = source.metadata.clone();
        noko_runner::loop_guard::clear_session_state(&mut metadata);
        history::apply_review_overlay(&mut variables, &mut metadata, review.variables)
            .map_err(|_| unavailable())?;
        if let Some((_, handover)) = &monitor {
            variables = json!({"_nokoMonitorHandover": handover});
            messages.clear();
        }
        if options.max_steps.is_some() {
            metadata["_nokoRecoveryWitness"]["maxSteps"] = json!(max_steps);
        }
        let mut destination = SessionSnapshot {
            session_id: destination_id.clone(),
            root_session_id: if preserve_history {
                source.root_session_id.clone()
            } else {
                family_root
            },
            parent_session_id: if preserve_history {
                Some(source_id.clone())
            } else {
                source.parent_session_id.clone()
            },
            workflow_id: source.workflow_id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: Some(target.clone()),
            created_at: now,
            updated_at: now,
            executions: Vec::new(),
            messages: if preserve_history {
                Vec::new()
            } else {
                messages
            },
            variables,
            recovery_lineage: Some(lineage),
            metadata,
        };
        // The destination launches claimed like a fresh run, so that it resumes
        // after a crash; a call or a fanout wave is also journaled under that
        // claim. Both need the same claimable steps as a launch.
        let run_registration = self.run_registration(&before_override, &driver);
        let unclaimable_step = validated.workflow.steps.iter().find(|step| {
            !({
                super::route_witness::claims_by_dispatch(calls, &driver, step)
                    || run_registration.as_ref().is_some_and(|registration| {
                        self.factory.selects_registered_driver(
                            &driver,
                            step,
                            &destination,
                            &registration.driver,
                        )
                    })
                    || matches!(
                        driver.nodes.get(&step.step.node_id),
                        Some(DispatchNode::Projection)
                    )
                    || gather
                        .as_ref()
                        .is_some_and(|witness| witness.matches(&driver, step))
            })
        });
        let claimable = self.locks.is_some() && unclaimable_step.is_none();
        if !claimable && self.locks.is_some() && !calls {
            // A rerun that cannot be claimed cannot be resumed after a crash.
            let named = unclaimable_step
                .map(|step| {
                    format!(
                        "Step '{}' ({} node '{}'): ",
                        step.step.id.as_str(),
                        super::route_witness::step_kind(&driver, step),
                        step.step.node_id.as_str(),
                    )
                })
                .unwrap_or_default();
            return Err(reject(
                "INVALID_EXECUTION",
                &format!(
                    "{named}This rerun cannot run under a durable claim on this host, so it \
                     could not be resumed after a crash and is not launched: this host has no \
                     claimed driver for every step"
                ),
            ));
        }
        if calls && !claimable {
            return Err(reject(
                "INVALID_EXECUTION",
                "Cross-workflow transitions need a claimed run: this host has no claimed \
                 driver for every caller agent step",
            ));
        }
        let generation = claimable.then(|| uuid::Uuid::new_v4().to_string());
        let cancel = CancellationToken::new();
        let (completion_tx, completion) = watch::channel(false);
        let live_id = if monitor.is_some() {
            destination_id.as_str().to_owned()
        } else {
            input.session_id.clone()
        };
        {
            let mut runs = self.runs.lock().map_err(|_| unavailable())?;
            if runs.contains_key(&input.session_id) {
                return Err(unavailable());
            }
            let mut destinations = self.rerun_destinations.lock().map_err(|_| unavailable())?;
            let commit = if preserve_history {
                let mut commit = history::prepare_preserved(
                    self.store.as_ref(),
                    &source,
                    destination.clone(),
                    &validated.workflow,
                    &serde_json::to_value(&trusted.payloads).map_err(|_| unavailable())?,
                    &target,
                    (principal.id(), &name),
                )
                .map_err(rerun_history_error)?;
                commit.review_execution_ids = review.execution_ids;
                commit.expected_review_receipts = review.receipt_bindings;
                for ancestor in review.ancestors {
                    if !commit
                        .expected_ancestors
                        .iter()
                        .any(|v| v.session_id == ancestor.session_id)
                    {
                        commit.expected_ancestors.push(ancestor);
                    }
                }
                commit
            } else {
                RerunCommit {
                    expected_source: source,
                    expected_ancestors: review.ancestors,
                    selected_execution_ids: vec![],
                    review_execution_ids: review.execution_ids,
                    expected_review_receipts: review.receipt_bindings,
                    preserve_history: false,
                    destination: destination.clone(),
                    owner: principal.id().to_owned(),
                    workflow_name: name,
                }
            };
            if let Some(generation) = &generation {
                self.store
                    .commit_claimed_rerun(
                        &commit,
                        admission.as_ref(),
                        destination_admission.as_ref(),
                        serve_admission,
                        monitor.as_ref().map(|(epoch, _)| *epoch),
                        generation,
                    )
                    .map_err(rerun_history_error)?;
            } else if let Some((epoch, _)) = &monitor {
                self.store
                    .commit_monitor_rerun(
                        &commit,
                        admission.as_ref(),
                        destination_admission.as_ref(),
                        *epoch,
                    )
                    .map_err(rerun_history_error)?;
            } else if serve_admission {
                self.store
                    .commit_serve_rerun_with_destination_admission(
                        &commit,
                        admission.as_ref(),
                        destination_admission.as_ref(),
                    )
                    .map_err(rerun_history_error)?;
            } else {
                self.store
                    .commit_rerun_with_destination_admission(
                        &commit,
                        admission.as_ref(),
                        destination_admission.as_ref(),
                    )
                    .map_err(rerun_history_error)?;
            }
            destination = commit.destination;
            destinations.insert(input.session_id.clone(), destination_id.as_str().into());
            runs.insert(
                live_id.clone(),
                LiveRun {
                    owner: principal.id().to_owned(),
                    workflow: input.workflow_id.clone(),
                    cancel: cancel.clone(),
                    completion,
                },
            );
        }
        let guard = LiveGuard {
            runs: self.runs.clone(),
            id: live_id,
        };
        let destinations = self.rerun_destinations.clone();
        let source_key = input.session_id.clone();
        let store = self.store.clone();
        let clock = self.clock.clone();
        let factory = self.factory.clone();
        let direct_driver = run_registration.clone();
        let local_routes = self.local_routes;
        let owner_id = principal.id().to_owned();
        let monitor_response = if monitor.is_some() {
            let lineage = destination
                .recovery_lineage
                .as_ref()
                .ok_or_else(unavailable)?;
            Some(SessionMutationPayload {
                result: ControlPlaneResult {
                    accepted: true,
                    status: "found".into(),
                    diagnostics: vec![],
                },
                session_id: Some(destination.session_id.as_str().into()),
                status: Some("running".into()),
                lineage: Some(SessionLineage {
                    session_id: destination.session_id.as_str().into(),
                    parent_session_id: lineage.parent_session_id.clone(),
                    root_session_id: lineage.root_session_id.clone().ok_or_else(unavailable)?,
                    entry_mode: "rerun".into(),
                    source_step_id: lineage.source_step_id.clone(),
                }),
            })
        } else {
            None
        };
        let task = tokio::spawn(async move {
            let _source_lock = source_lock;
            let _destination_lock = destination_lock;
            let _guard = guard;
            let context = ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            };
            let request = PreflightRequest {
                definition: trusted.definition,
                payloads: &trusted.payloads,
                fresh: false,
                resume: false,
                rerun: true,
                max_steps,
                max_loop_iterations: effective_loop_iterations,
                stall_recovery: stall.as_ref(),
                supports_live_cross_workflow: local_routes,
            };
            let max_concurrency = launch_overrides.as_ref().and_then(|o| o.max_concurrency);
            let capped = launch_overrides::CappedDriver {
                inner: &driver,
                cap: max_concurrency.map_or(usize::MAX, |n| n as usize),
            };
            // A claimed attempt also records the route that recovery authenticates.
            let witness_driver = super::route_witness::WitnessDriver {
                driver: &driver,
                external_callees: external_callees.as_deref(),
                registration: direct_driver.as_deref(),
                gather: gather.as_ref(),
                fanout_cap: max_concurrency.map(|n| n as usize),
                factory: factory.as_ref(),
                store: store.as_ref(),
                owner: &owner_id,
                limits: noko_runner::runner::execution::CalleeLaunchLimits {
                    max_steps,
                    max_loop_iterations: loop_override,
                },
            };
            let selected: &dyn StepExecutionDriver = if generation.is_some() {
                &witness_driver
            } else {
                &capped
            };
            let runtime = SequentialRun {
                default_step_timeout_ms: default_timeout_ms,
                store: store.as_ref(),
                clock,
                driver: selected,
                observers: &[],
                cancel,
            };
            let result = match &generation {
                Some(generation) => {
                    let outcome = async {
                        let claim = noko_store_sqlite::attempt_proof::ClaimedStore::bind(
                            store.as_ref(),
                            &destination,
                            &owner_id,
                            generation,
                        )?;
                        runner
                            .run_sequential_claimed_rerun(
                                request,
                                &context,
                                destination,
                                &runtime,
                                store.as_ref(),
                                &claim,
                            )
                            .await
                    }
                    .await;
                    if outcome.is_err() {
                        // Releases only an undispatched reservation.
                        let _ = noko_store_sqlite::attempt_proof::release_reserved(
                            store.as_ref(),
                            &destination_id,
                            &owner_id,
                            generation,
                        );
                    }
                    outcome
                }
                None => {
                    runner
                        .run_sequential_rerun_published(
                            request,
                            &context,
                            destination,
                            &runtime,
                            store.as_ref(),
                        )
                        .await
                }
            };
            let result = match result {
                Ok(snapshot) => Ok(snapshot),
                Err(_) => store.load(&destination_id).and_then(|snapshot| {
                    if snapshot.status.is_terminal() {
                        Ok(snapshot)
                    } else {
                        Err(StoreError::InvalidHistory("rerun failed".into()))
                    }
                }),
            };
            if store
                .load(&destination_id)
                .is_ok_and(|snapshot| snapshot.status.is_terminal())
            {
                factory.complete_session(&destination_id);
            }
            let _ = completion_tx.send(true);
            if let Ok(mut map) = destinations.lock() {
                map.remove(&source_key);
            }
            result
        });
        if let Some(response) = monitor_response {
            return Ok(response);
        }
        let snapshot = task
            .await
            .map_err(|_| unavailable())?
            .map_err(|_| unavailable())?;
        let status = match snapshot.status {
            SessionStatus::Completed => "completed",
            SessionStatus::Failed => "failed",
            SessionStatus::Cancelled => "cancelled",
            _ => return Err(unavailable()),
        };
        let lineage = snapshot.recovery_lineage.as_ref().ok_or_else(unavailable)?;
        Ok(SessionMutationPayload {
            result: ControlPlaneResult {
                accepted: true,
                status: "found".into(),
                diagnostics: vec![],
            },
            session_id: Some(snapshot.session_id.as_str().into()),
            status: Some(status.into()),
            lineage: Some(SessionLineage {
                session_id: snapshot.session_id.as_str().into(),
                parent_session_id: lineage.parent_session_id.clone(),
                root_session_id: lineage.root_session_id.clone().ok_or_else(unavailable)?,
                entry_mode: "rerun".into(),
                source_step_id: lineage.source_step_id.clone(),
            }),
        })
    }
}
