//! Host-only inbound execution entry point.
use super::*;
use noko_runner::runner::execution::StepExecutionDriver;

#[path = "git_diagnostic.rs"]
mod git_diagnostic;

impl SqliteExecutionProvider {
    pub async fn execute_inbound_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        event: Option<super::TrustedInboundEvent>,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_controlled_workflow(principal, input, event, LaunchControls::default())
            .await
    }

    /// Execute with host-provided cancellation and session notification controls.
    pub async fn execute_controlled_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        event: Option<super::TrustedInboundEvent>,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_controlled_workflow_with_options(
            principal,
            input,
            event,
            controls,
            ExecuteWorkflowOptionsInput::default(),
        )
        .await
    }

    /// Execute with host controls and workflow launch options.
    pub async fn execute_controlled_workflow_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        event: Option<super::TrustedInboundEvent>,
        controls: LaunchControls,
        options: ExecuteWorkflowOptionsInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_with_lineage(
            principal,
            input,
            event,
            controls,
            LaunchLineage::root(),
            options,
            false,
        )
        .await
    }

    /// Execute a workflow launched by the serve host, atomically admitting it to monitoring.
    pub async fn execute_serve_workflow_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_with_lineage(
            principal,
            input,
            None,
            controls,
            LaunchLineage::root(),
            options,
            true,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)] // Host admission and lineage are independent controls.
    pub(super) async fn execute_with_lineage(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        event: Option<super::TrustedInboundEvent>,
        controls: LaunchControls,
        lineage: LaunchLineage,
        options: ExecuteWorkflowOptionsInput,
        serve_admission: bool,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        validate_linked_event(&lineage, event.is_some())?;
        let parent = lineage
            .parent
            .as_ref()
            .map(|id| {
                self.store
                    .try_load_owned_snapshot(id, principal.id())
                    .ok()
                    .flatten()
                    .map(|(_, snapshot)| (snapshot.root_session_id, id.clone()))
                    .ok_or_else(|| reject("SESSION_NOT_FOUND", "Session not found"))
            })
            .transpose()?;
        let authenticated_owner = principal.owner()?;
        if input.bot_id.is_some() {
            return Err(reject(
                "UNSUPPORTED_OVERRIDE",
                "Execution override is not supported",
            ));
        }
        let (mut trusted, instance_digest) = self.factory.resolve_with_instance_digest(
            &input.workflow_name,
            input.instance_identity.as_deref(),
        )?;
        if serve_admission {
            let pool = trusted
                .definition
                .authored()
                .defaults
                .autonomous_pool
                .as_ref();
            if let Some(pool) = pool {
                pool.validate_non_host()
                    .map_err(|message| reject("INVALID_EXECUTION", message))?;
                if pool.enabled.unwrap_or(true) {
                    return Err(reject(
                        "AUTONOMY_NOT_AVAILABLE",
                        "autonomous pools are not available in this release",
                    ));
                }
            }
            // No pool can be running while production autonomy is deferred.
            if input.topic.is_some() {
                return Err(reject(
                    "TOPIC_POOL_NOT_ENABLED",
                    "topic autonomous pool is not enabled",
                ));
            }
        } else if input.topic.is_some() {
            return Err(reject("INVALID_EXECUTION", "topic requires a serve launch"));
        }
        if !serve_admission {
            noko_workflow::model::validate_direct_run_pool(
                trusted
                    .definition
                    .authored()
                    .defaults
                    .autonomous_pool
                    .as_ref(),
            )
            .map_err(|message| reject("INVALID_EXECUTION", message))?;
        }
        if trusted.max_loop_iterations == 0 {
            trusted.max_loop_iterations = trusted.definition.effective_loop_limit();
        }
        let instance_binding = match (
            input.instance_identity.as_deref(),
            instance_digest.as_deref(),
        ) {
            (None, None) => None,
            (Some(identity), Some(digest))
                if !identity.is_empty() && launch_overrides::valid_instance_digest(digest) =>
            {
                Some(launch_overrides::instance_binding(
                    identity, digest, &trusted,
                ))
            }
            _ => return Err(unavailable()),
        };
        let external_callees = if let Some(preflight) = &self.external_callee_preflight {
            preflight
                .prepare(principal, &trusted.definition, false)
                .await?
        } else {
            None
        };
        let launch_overrides =
            launch_overrides::LaunchOverrides::parse(&input, &options, &trusted)?;
        trusted.payloads = launch_overrides.apply_payloads(&trusted.payloads)?;
        let default_timeout_ms = input
            .default_timeout_ms
            .map(|n| {
                u64::try_from(n)
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| reject("INVALID_EXECUTION", "defaultTimeoutMs must be positive"))
            })
            .transpose()?;
        let stall_recovery = input.stall_recovery.map(overrides::parse).transpose()?;
        let max_steps = input
            .max_steps
            .map(|n| {
                u64::try_from(n)
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| reject("INVALID_EXECUTION", "maxSteps must be positive"))
            })
            .transpose()?
            .or_else(|| {
                launch_overrides
                    .disable_default_loop_guard
                    .then_some(launch_overrides::DISABLED_LOOP_GUARD_MAX_STEPS)
            });
        let loop_override = input
            .max_loop_iterations
            .map(|n| {
                u64::try_from(n).ok().filter(|n| *n > 0).ok_or_else(|| {
                    reject("INVALID_EXECUTION", "maxLoopIterations must be positive")
                })
            })
            .transpose()?;
        let variables = input
            .runtime_variables
            .map(|v| v.to_value().into_json())
            .transpose()
            .map_err(|_| reject("INVALID_EXECUTION", "Invalid runtime variables"))?
            .unwrap_or_else(|| json!({}));
        let effective_loop_iterations = loop_override.unwrap_or(trusted.max_loop_iterations);
        let mut admission = timeout_admission(
            loop_override,
            trusted.max_loop_iterations,
            max_steps,
            default_timeout_ms,
        );
        // Bind monitoring to the validated launch definition, not the mutable catalog.
        admission["monitorPolicy"] =
            serde_json::to_value(&trusted.definition.authored().defaults.monitor_instance)
                .map_err(|_| reject("INVALID_EXECUTION", "Invalid monitor policy"))?;
        admission["monitorWorkflow"] = serde_json::to_value(trusted.definition.authored())
            .map_err(|_| reject("INVALID_EXECUTION", "Invalid monitor workflow"))?;
        if let Some(binding) = &instance_binding {
            admission["instanceBinding"] = binding.clone();
        }
        let artifact_binding = self.factory.artifact_binding(&trusted)?;
        if let Some(binding) = &artifact_binding {
            admission["artifactBinding"] = binding.clone();
        }
        if !launch_overrides.is_default() {
            admission["launchOverrides"] = launch_overrides.to_json();
            admission["launchOverridesSha256"] = json!(launch_overrides.digest());
        }
        if let Some(pin) = trusted.definition.source_pin() {
            admission["version"] = json!(3);
            admission["workflowSource"] = source_pin_json(pin);
        }
        let context = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let request = || PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps,
            max_loop_iterations: effective_loop_iterations,
            stall_recovery: stall_recovery.as_ref(),
            supports_live_cross_workflow: self.local_routes,
        };
        let runner = WorkflowRunner::default();
        let validated = runner
            .prepare(request(), &context)
            .map_err(|_| reject("INVALID_EXECUTION", "Workflow failed validation"))?;
        if launch_overrides.entry_step.as_ref().is_some_and(|id| {
            !validated
                .workflow
                .steps
                .iter()
                .any(|step| &step.step.id == id)
        }) {
            return Err(reject("INVALID_EXECUTION", "Entry step not found"));
        }
        if let Some(id) = &lineage.session_id {
            let store = Arc::clone(&self.store);
            let id = id.clone();
            let result = crate::offload::offload(
                || reject("EXECUTION_FAILED", "Unable to check session"),
                move || Ok(store.load(&id)),
            )
            .await?;
            match result {
                Ok(_) => return Err(reject("SESSION_CONFLICT", "Session already exists")),
                Err(StoreError::NotFound) => {}
                Err(_) => return Err(reject("EXECUTION_FAILED", "Unable to check session")),
            }
        }
        let id = match lineage.session_id {
            Some(id) => id,
            None => SessionId::new(uuid::Uuid::new_v4().to_string())
                .map_err(|_| reject("EXECUTION_FAILED", "Unable to create session"))?,
        };
        let mut driver = self.admitted_driver_for_event(
            &validated.workflow,
            &trusted.payloads,
            &authenticated_owner,
            event.as_ref(),
            &id,
        )?;
        let before_override = driver.monitored.clone();
        let effective_stall = stall_recovery
            .as_ref()
            .map(|policy| {
                self.override_driver(&validated.workflow, &mut driver, &trusted.payloads, policy)
            })
            .transpose()?;
        noko_runner::runner::execution::validate_timeout_routes(
            &validated.workflow,
            serde_json::to_value(&trusted.payloads).ok().as_ref(),
            default_timeout_ms,
            &driver,
        )
        .map_err(|_| {
            reject(
                "INVALID_EXECUTION",
                &timeout_route_rejection(&validated.workflow, &trusted.payloads, &driver),
            )
        })?;
        // Callee preflight, entry and timeout routes are proven for the whole
        // reachable graph before any session exists, so a failing callee at any
        // depth leaves none behind.
        // A host command node is refused here whether or not it declares a
        // timeout or calls a workflow, so the refusal names the rule (P7-11,
        // D-P11-BUNDLE-CMD) before any session exists.
        if let Some(message) =
            host_command_rejection(&validated.workflow, &trusted.payloads, &driver)
        {
            return Err(reject("INVALID_EXECUTION", &message));
        }
        if calls_workflows(&validated.workflow) || fans_out_externally(&validated.workflow) {
            admit_callees(
                &runner,
                &validated.workflow,
                external_callees
                    .as_deref()
                    .or_else(|| driver.external_callees()),
                default_timeout_ms,
            )?;
        }
        let session = id.as_str().to_owned();
        let workflow = validated
            .workflow
            .definition
            .authored()
            .id
            .as_str()
            .to_owned();
        let lock = if self.locks.is_some() {
            Some(self.acquire_lock(&session).await?)
        } else {
            None
        };
        let loop_config =
            json!({"version": 1, "input": loop_override, "trusted": trusted.max_loop_iterations});
        let mut witness = json!({
            "definition": trusted.definition.authored(),
            "payloads": trusted.payloads,
            "instance": input.instance_identity,
            "maxSteps": max_steps,
            "maxLoopIterations": effective_loop_iterations,
            "loopOverride": loop_config,
            "defaultTimeoutMs": default_timeout_ms,
        });
        if let Some(binding) = instance_binding {
            witness["instanceBinding"] = binding;
        }
        if let Some(binding) = artifact_binding {
            witness["artifactBinding"] = binding;
        }
        if !launch_overrides.is_default() {
            witness["launchOverrides"] = launch_overrides.to_json();
        }
        if let Some(policy) = &stall_recovery {
            witness["stallRecovery"] = json!({"input": policy, "effective": effective_stall});
        }
        if self.local_routes {
            witness["localRoutes"] = json!(true);
        }
        let mut metadata = json!({"_nokoRecoveryWitness": witness, "_nokoLoopOverrideVersion": loop_config, "_nokoDefaultTimeoutVersion": 1});
        if !launch_overrides.is_default() {
            metadata["_nokoLaunchOverridesVersion"] = json!(1);
        }
        if launch_overrides.disable_default_loop_guard {
            metadata[noko_runner::loop_guard::DISABLE_DEFAULT_GUARD_KEY] = json!(true);
        }
        if let Some(entry) = &launch_overrides.entry_step {
            metadata["_nokoEntryStep"] = json!(entry);
        }
        if stall_recovery.is_some() {
            metadata["_nokoStallOverrideVersion"] = json!(1);
        }
        let now = self.clock.now();
        let initial_snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: parent
                .as_ref()
                .map_or_else(|| id.clone(), |(root, _)| root.clone()),
            parent_session_id: parent.as_ref().map(|(_, id)| id.clone()),
            workflow_id: validated.workflow.definition.authored().id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: launch_overrides.entry_step.clone().or_else(|| {
                validated
                    .workflow
                    .steps
                    .first()
                    .map(|step| step.step.id.clone())
            }),
            created_at: now,
            updated_at: now,
            executions: Vec::new(),
            messages: Vec::new(),
            variables: variables.clone(),
            recovery_lineage: None,
            metadata: metadata.clone(),
        };
        let run_registration = self.run_registration(&before_override, &driver);
        let gather = self.factory.gather_route_witness(&driver);
        let calls = calls_workflows(&validated.workflow);
        let claimable = |step: &noko_workflow::validate::ValidatedStep| {
            super::route_witness::claims_by_dispatch(calls, &driver, step)
                || run_registration.as_ref().is_some_and(|registration| {
                    self.factory.selects_registered_driver(
                        &driver,
                        step,
                        &initial_snapshot,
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
        };
        let unclaimable = validated
            .workflow
            .steps
            .iter()
            .find(|step| !claimable(step));
        let claimed_launch = lock.is_some() && unclaimable.is_none();
        // A run that cannot be claimed cannot be resumed after a crash, and a
        // cross-workflow call journals its callee under the caller's claim.
        if let Some(step) = unclaimable.filter(|_| lock.is_some() || calls) {
            return Err(reject(
                "INVALID_EXECUTION",
                &format!(
                    "Step '{}' ({} node '{}') cannot run under a durable claim on this host, so \
                     the run could not be resumed after a crash and is not launched: this host \
                     has no claimed driver for it",
                    step.step.id.as_str(),
                    // Reaching here means the gather had no host grant.
                    if super::route_witness::is_array_gather(step) {
                        "array-gather add-on without a host grant"
                    } else {
                        super::route_witness::step_kind(&driver, step)
                    },
                    step.step.node_id.as_str(),
                ),
            ));
        }
        let cancel = controls
            .cancel
            .map_or_else(CancellationToken::new, |p| p.child_token());
        let (completion_tx, completion) = watch::channel(false);
        {
            let mut runs = self
                .runs
                .lock()
                .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?;
            if runs.contains_key(&session) {
                return Err(reject("SESSION_CONFLICT", "Session already running"));
            }
            runs.insert(
                session.clone(),
                LiveRun {
                    owner: principal.id().to_owned(),
                    workflow,
                    cancel: cancel.clone(),
                    completion,
                },
            );
        }
        if let Some(sender) = controls.session_started {
            let _ = sender.send(session.clone());
        }
        let _guard = LiveGuard {
            runs: self.runs.clone(),
            id: session.clone(),
        };
        let store = self.store.clone();
        let clock = self.clock.clone();
        let owner = principal.id().to_owned();
        let direct_driver = run_registration.clone();
        let local_routes = self.local_routes;
        let factory = self.factory.clone();
        // Read before the driver and session identity move into the run task.
        let git_steps = git_diagnostic::git_steps(&validated.workflow);
        let repository = driver
            .fanout_workspace_root()
            .map(std::path::Path::to_path_buf);
        let failed_session = id.clone();
        let task = tokio::spawn(async move {
            let _guard = _guard;
            let _lock = lock;
            let store = OwnedStore {
                store: &store,
                id: id.clone(),
                owner: &owner,
                name: &trusted.name,
                admission: &admission,
                created: Mutex::new(false),
                inbound: event.as_ref(),
                receipt_error: Mutex::new(None),
                lineage: parent,
                serve_admission,
            };
            let context = ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            };
            let request = PreflightRequest {
                definition: trusted.definition,
                payloads: &trusted.payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps,
                max_loop_iterations: effective_loop_iterations,
                stall_recovery: stall_recovery.as_ref(),
                supports_live_cross_workflow: local_routes,
            };
            let witness_driver = super::route_witness::WitnessDriver {
                driver: &driver,
                external_callees: external_callees.as_deref(),
                registration: direct_driver.as_deref(),
                gather: gather.as_ref(),
                fanout_cap: launch_overrides.max_concurrency.map(|cap| cap as usize),
                factory: factory.as_ref(),
                store: store.store,
                owner: &owner,
                limits: noko_runner::runner::execution::CalleeLaunchLimits {
                    max_steps,
                    max_loop_iterations: loop_override,
                },
            };
            let runtime = SequentialRun {
                default_step_timeout_ms: default_timeout_ms,
                store: &store,
                clock,
                driver: &witness_driver,
                observers: &[],
                cancel,
            };
            let result = if claimed_launch {
                let generation = uuid::Uuid::new_v4().to_string();
                let outcome = async {
                    store.create_initial(&initial_snapshot, Some(&generation))?;
                    *store.created.lock().map_err(|_| {
                        StoreError::Backend("execution store lock poisoned".into())
                    })? = true;
                    let claim = noko_store_sqlite::attempt_proof::ClaimedStore::bind(
                        store.store,
                        &initial_snapshot,
                        &owner,
                        &generation,
                    )?;
                    runner
                        .run_sequential_claimed_fresh(
                            request,
                            &context,
                            initial_snapshot,
                            &runtime,
                            &store,
                            &claim,
                        )
                        .await
                }
                .await;
                if outcome.is_err() {
                    // This only releases an undispatched reservation. An active attempt
                    // remains fenced until its disposition is proven.
                    let _ = noko_store_sqlite::attempt_proof::release_reserved(
                        store.store,
                        &id,
                        &owner,
                        &generation,
                    );
                }
                outcome
            } else {
                runner
                    .run_sequential_with_initial_state_published(
                        request,
                        &context,
                        id.clone(),
                        &runtime,
                        (variables, metadata),
                        &store,
                    )
                    .await
            };
            if store
                .load(&id)
                .is_ok_and(|snapshot| snapshot.status.is_terminal())
            {
                factory.complete_session(&id);
            }
            let _ = completion_tx.send(true);
            let receipt_error = store.receipt_error.lock().ok().and_then(|failure| *failure);
            (result, receipt_error)
        });
        let (result, receipt_error) = task
            .await
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        let snapshot = result.map_err(|error| {
            if let Some(message) = git_diagnostic::timed_out(
                &*self.store,
                &failed_session,
                &git_steps,
                repository.as_deref(),
            ) {
                return reject("EXECUTION_FAILED", &message);
            }
            if let noko_runner::runner::execution::SequentialRunError::Step(failure) = &error
                && failure.kind == noko_session::FailureKind::PolicyBlocked
                && failure.message == "external_callee_cycle"
            {
                return reject("external_callee_cycle", "External workflow cycle rejected");
            }
            receipt_error.map_or_else(
                || reject("EXECUTION_FAILED", "Workflow execution failed"),
                |code| reject(code, "Inbound receipt admission failed"),
            )
        })?;
        let status = match snapshot.status {
            SessionStatus::Completed => "completed",
            SessionStatus::Cancelled => "cancelled",
            SessionStatus::Failed => "failed",
            _ => "running",
        };
        Ok(ExecuteWorkflowPayload {
            workflow_execution_id: session.clone(),
            session_id: session,
            status: status.into(),
            exit_code: i32::from(snapshot.status != SessionStatus::Completed),
        })
    }
}

/// Reject a launch, rerun or Work admission whose callee graph the runner would
/// refuse. It has no side effects.
pub fn admit_callees(
    runner: &WorkflowRunner,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    resolver: Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver>,
    default_timeout_ms: Option<u64>,
) -> Result<(), ExecutionRejection> {
    use noko_runner::runner::execution::SequentialRunError;
    noko_runner::runner::fanout::external::admit_launch_callees(
        runner,
        workflow,
        resolver,
        default_timeout_ms,
    )
    .map_err(|error| {
        let reason = match error {
            SequentialRunError::Step(failure) => failure.message,
            other => other.to_string(),
        };
        if reason == "external_callee_cycle" {
            return reject("external_callee_cycle", "External workflow cycle rejected");
        }
        reject(
            "INVALID_EXECUTION",
            &format!("external callee admission failed: {reason}"),
        )
    })
}

pub(crate) fn calls_workflows(workflow: &noko_workflow::validate::ValidatedWorkflow) -> bool {
    workflow.definition.transitions().iter().any(|edge| {
        matches!(
            edge.target,
            noko_workflow::model::TransitionTarget::CrossWorkflow { .. }
        )
    })
}

pub(crate) fn fans_out_externally(workflow: &noko_workflow::validate::ValidatedWorkflow) -> bool {
    workflow.definition.transitions().iter().any(|edge| {
        matches!(
            edge.target,
            noko_workflow::model::TransitionTarget::Fanout {
                external_workflow_id: Some(_),
                ..
            }
        )
    })
}

fn validate_linked_event(
    lineage: &LaunchLineage,
    has_event: bool,
) -> Result<(), ExecutionRejection> {
    if has_event && (lineage.parent.is_some() || lineage.session_id.is_some()) {
        return Err(reject(
            "INVALID_EXECUTION",
            "Linked launches cannot carry inbound events",
        ));
    }
    Ok(())
}

/// The ratified refusal of a host command node that has no execution route.
fn host_command_rejection(
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    driver: &dyn noko_runner::runner::execution::StepExecutionDriver,
) -> Option<String> {
    let authored = workflow.definition.authored();
    let command = workflow.steps.iter().find(|step| {
        let id = &step.step.node_id;
        let payload = payloads.get(id);
        let node = authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .find(|node| &node.id == id);
        let is_command = node
            .is_some_and(|node| matches!(node.kind, noko_workflow::model::NodeKind::Command(_)))
            || payload
                .and_then(|value| value.get("nodeType"))
                .and_then(serde_json::Value::as_str)
                == Some("command");
        let sandboxed = payload
            .and_then(|value| value.pointer("/sandbox/backend"))
            .and_then(serde_json::Value::as_str)
            == Some("container");
        is_command && !sandboxed && !driver.supports_workflow_step_timeout(workflow, step)
    });
    command.map(|step| {
        format!(
            "Command node {} is rejected: authored host command nodes are not executed \
             (ratified rule P7-11); use a container node, or set the command node's \
             sandbox.backend to \"container\"",
            step.step.node_id.as_str()
        )
    })
}

/// Explain a timeout route rejection. Authored host command nodes have no
/// execution route (ratified rule P7-11), so name the node instead of reporting
/// the timeout that happened to expose it.
fn timeout_route_rejection(
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    driver: &dyn noko_runner::runner::execution::StepExecutionDriver,
) -> String {
    let git = workflow
        .steps
        .iter()
        .find_map(|step| match &step.plugin_target {
            Some(noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id })
                if canonical_id.as_str().starts_with("noko/git-")
                    && !driver.supports_workflow_step_timeout(workflow, step) =>
            {
                Some((step.step.id.as_str(), canonical_id.as_str()))
            }
            _ => None,
        });
    match host_command_rejection(workflow, payloads, driver) {
        Some(message) => message,
        None => match git {
            Some((step, add_on)) => format!(
                "Workflow timeout route is unsupported: step {step} runs {add_on}, which has no \
                 step timeout contract yet; remove nodeTimeoutMs and timeoutMs for git steps"
            ),
            None => "Workflow timeout route is unsupported".into(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn linked_launch_rejects_inbound_event() {
        let lineage = LaunchLineage {
            session_id: None,
            parent: Some(SessionId::new("parent").unwrap()),
        };
        assert_eq!(
            validate_linked_event(&lineage, true).err().unwrap().code,
            "INVALID_EXECUTION"
        );
    }
}
