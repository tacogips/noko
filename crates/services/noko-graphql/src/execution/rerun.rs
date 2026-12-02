//! Owner-bound ordinary rerun admission and execution.
use super::*;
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
    pub(super) async fn rerun_owned(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let source_id = SessionId::new(&input.session_id).map_err(|_| unavailable())?;
        let source_lock = self.acquire_lock(source_id.as_str()).await?;
        let loaded = self
            .store
            .load_owned_snapshot_with_admission(&source_id, principal.id())
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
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
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let validated = runner
            .prepare(request(), &context)
            .map_err(|_| unavailable())?;
        if trusted.name != name
            || validated.workflow.definition.authored().id != source.workflow_id
            || witness.get("definition") != expected.get("definition")
            || witness.get("payloads") != expected.get("payloads")
            || validated
                .workflow
                .definition
                .transitions()
                .iter()
                .any(|t| !matches!(t.target, TransitionTarget::Local { .. }))
        {
            return Err(unavailable());
        }
        let target = StepId::new(&input.step_id).map_err(|_| unavailable())?;
        let reachable = reachable_steps(&validated.workflow, &target).ok_or_else(unavailable)?;
        let owner = principal.owner().map_err(|_| unavailable())?;
        let mut driver = self
            .admitted_driver(&validated.workflow, &trusted.payloads, &owner)
            .map_err(|_| unavailable())?;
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
        history::apply_review_overlay(&mut variables, &mut metadata, review.variables)
            .map_err(|_| unavailable())?;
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
        let cancel = CancellationToken::new();
        let (completion_tx, completion) = watch::channel(false);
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
            self.store
                .commit_rerun_with_destination_admission(
                    &commit,
                    admission.as_ref(),
                    destination_admission.as_ref(),
                )
                .map_err(rerun_history_error)?;
            destination = commit.destination;
            destinations.insert(input.session_id.clone(), destination_id.as_str().into());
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
        let guard = LiveGuard {
            runs: self.runs.clone(),
            id: input.session_id.clone(),
        };
        let destinations = self.rerun_destinations.clone();
        let source_key = input.session_id.clone();
        let store = self.store.clone();
        let clock = self.clock.clone();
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
                supports_live_cross_workflow: false,
            };
            let capped = launch_overrides::CappedDriver {
                inner: &driver,
                cap: launch_overrides
                    .as_ref()
                    .and_then(|o| o.max_concurrency)
                    .map_or(usize::MAX, |n| n as usize),
            };
            let runtime = SequentialRun {
                default_step_timeout_ms: default_timeout_ms,
                store: store.as_ref(),
                clock,
                driver: &capped,
                observers: &[],
                cancel,
            };
            let result = runner
                .run_sequential_rerun_published(
                    request,
                    &context,
                    destination,
                    &runtime,
                    store.as_ref(),
                )
                .await;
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
            let _ = completion_tx.send(true);
            if let Ok(mut map) = destinations.lock() {
                map.remove(&source_key);
            }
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
