//! Host-only inbound execution entry point.
use super::*;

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
        )
        .await
    }

    pub(super) async fn execute_with_lineage(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        event: Option<super::TrustedInboundEvent>,
        controls: LaunchControls,
        lineage: LaunchLineage,
        options: ExecuteWorkflowOptionsInput,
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
        let mut trusted = self
            .factory
            .resolve(&input.workflow_name, input.instance_identity.as_deref())?;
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
            supports_live_cross_workflow: false,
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
            match self.store.load(id) {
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
        .map_err(|_| reject("INVALID_EXECUTION", "Workflow timeout route is unsupported"))?;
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
        let gather = self.factory.gather_route_witness(&driver);
        let claimed_launch = lock.is_some()
            && validated.workflow.steps.iter().all(|step| {
                self.direct_driver.as_ref().is_some_and(|registration| {
                    self.factory.selects_registered_driver(
                        &driver,
                        step,
                        &initial_snapshot,
                        &registration.driver,
                    )
                }) || matches!(
                    driver.nodes.get(&step.step.node_id),
                    Some(DispatchNode::Projection)
                ) || gather
                    .as_ref()
                    .is_some_and(|witness| witness.matches(&driver, step))
            });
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
        let direct_driver = self.direct_driver.clone();
        let factory = self.factory.clone();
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
                supports_live_cross_workflow: false,
            };
            let witness_driver = super::route_witness::WitnessDriver {
                driver: &driver,
                registration: direct_driver.as_deref(),
                gather: gather.as_ref(),
                fanout_cap: launch_overrides.max_concurrency.map(|cap| cap as usize),
                factory: factory.as_ref(),
                store: store.store,
                owner: &owner,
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
                        id,
                        &runtime,
                        (variables, metadata),
                        &store,
                    )
                    .await
            };
            let _ = completion_tx.send(true);
            let receipt_error = store.receipt_error.lock().ok().and_then(|failure| *failure);
            (result, receipt_error)
        });
        let (result, receipt_error) = task
            .await
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        let snapshot = result.map_err(|_| {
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
