//! Owner-bound access to the shared SQLite execution provider.
use super::owner::local_owner;
use crate::composition::session_store::LocalSessionStore;
use noko_graphql::execution::DirectDriverRegistration;
use noko_graphql::execution::{
    ContinueSessionInput, ControlPlaneResult, ExecuteWorkflowInput, ExecuteWorkflowOptionsInput,
    ExecuteWorkflowPayload, ExecutionFactory, ExecutionProvider, ExecutionRejection,
    LaunchControls, LaunchLineage, RerunSessionInput, RerunSessionOptionsInput, ResumeSessionInput,
    SessionMutationPayload, SqliteExecutionProvider, TrustedInboundEvent, TrustedWorkflow,
};
use noko_runner::runner::execution::StepExecutionDriver;
use noko_session::{SessionId, SessionSnapshot, StoreError};
use std::sync::Arc;

/// Local run controls passed by linked executions.
#[derive(Default)]
pub(crate) struct LocalRunOverrides {}
impl LocalRunOverrides {
    pub(crate) fn validate(&self) -> Result<(), ExecutionRejection> {
        Ok(())
    }
}

#[derive(Default)]
pub(crate) struct LocalResumeOverrides {
    pub max_steps: Option<i32>,
    pub retry_failed_step: bool,
    /// Interrupted branch executions the operator accepts to run again.
    pub acknowledge_interrupted: Vec<String>,
}

pub(crate) struct ResolvedCaller {
    pub name: String,
    pub id: noko_workflow::model::WorkflowId,
}

pub(crate) struct LocalExecution {
    pub(super) provider: Arc<SqliteExecutionProvider>,
    pub(super) factory: Arc<dyn ExecutionFactory>,
    pub(super) store: LocalSessionStore,
    pub(super) monitored: Arc<dyn StepExecutionDriver>,
    pub(super) identity: String,
    pub(super) temporary: Option<tempfile::TempDir>,
    #[allow(dead_code)] // Keeps staged DB catalog bundle alive for this execution.
    pub(super) staged_catalog: Option<tempfile::TempDir>,
    pub(super) callee_preparer: Option<Arc<super::external_callee::CalleePreparer>>,
    #[allow(dead_code)] // Keeps native execution resources alive for this host.
    pub(super) native_lifecycle: Option<Arc<noko_adapter::NativeLifecycle>>,
}
fn local_provider(
    store: &LocalSessionStore,
    factory: Arc<dyn ExecutionFactory>,
    identity: &str,
    monitored: Arc<dyn StepExecutionDriver>,
) -> Result<SqliteExecutionProvider, &'static str> {
    let registration = DirectDriverRegistration::new(identity.to_owned(), monitored)?;
    Ok(SqliteExecutionProvider::new(
        store.store.clone(),
        factory,
        Arc::new(noko_clock::SystemClock),
    )
    .with_local_routes()
    .with_execution_locks(store.locks.clone())
    .with_direct_driver(registration))
}
impl LocalExecution {
    #[allow(dead_code)] // Used by the Work command integration.
    pub(crate) fn claimed_executor(
        &self,
        host: Arc<noko_graphql::handover::RuntimeHandoverHost>,
    ) -> noko_server::work_execution::ClaimedWorkExecutor {
        noko_server::work_execution::ClaimedWorkExecutor {
            factory: self.factory.clone(),
            host,
            store: self.store.store.clone(),
            clock: Arc::new(noko_clock::SystemClock),
        }
    }

    /// Validate a resolved workflow definition and its node payloads before reserving a remote
    /// takeover attempt.
    pub(crate) fn validate_workflow(&self, name: &str) -> Result<(), ExecutionRejection> {
        let trusted = self.factory.resolve(name, None)?;
        let context = noko_workflow::validate::ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        noko_workflow::validate::DefaultValidator
            .validate_with_payloads(trusted.definition, &trusted.payloads, &context)
            .map(|_| ())
            .map_err(|issues| ExecutionRejection {
                code: "INVALID_WORKFLOW".into(),
                message: format!(
                    "workflow validation failed: invalid workflow ({})",
                    issues
                        .iter()
                        .map(|issue| format!("{}: {}", issue.code, issue.message))
                        .collect::<Vec<_>>()
                        .join("; ")
                ),
            })
    }

    /// Prepare the cross-workflow and external callees of a claimed work run, as
    /// a launch does, and admit the whole graph before any row. `None` when the workflow calls no other workflow; else
    /// the returned execution owns the prepared drivers and must run the attempt.
    #[allow(dead_code)] // Used by the Work command integration.
    pub(crate) async fn prepare_work_callees(
        &self,
        name: &str,
    ) -> Result<Option<LocalExecution>, ExecutionRejection> {
        use noko_workflow::model::TransitionTarget;
        let Some(preparer) = &self.callee_preparer else {
            return Ok(None);
        };
        let trusted = self.factory.resolve(name, None)?;
        let calls = trusted.definition.transitions().iter().any(|edge| {
            matches!(
                edge.target,
                TransitionTarget::CrossWorkflow { .. }
                    | TransitionTarget::Fanout {
                        external_workflow_id: Some(_),
                        ..
                    }
            )
        });
        if !calls {
            return Ok(None);
        }
        let execution = preparer.fork(name).await?;
        let forked = execution
            .callee_preparer
            .as_ref()
            .ok_or_else(|| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "callee preparation unavailable".into(),
            })?;
        forked.prepare(&trusted.definition).await?;
        // The claimed run starts after its session row exists, so the checks a
        // launch makes on the prepared graph run here.
        noko_server::work_execution::admit_work_callees(execution.factory.as_ref(), name)?;
        Ok(Some(execution))
    }

    #[allow(dead_code)] // Used by the Work command integration.
    pub(crate) fn sqlite_store(&self) -> Arc<noko_store_sqlite::SqliteStore> {
        self.store.store.clone()
    }

    #[allow(dead_code)] // Used by the Work command integration.
    pub(crate) fn owner_id(&self) -> String {
        local_owner().id().to_string()
    }
    #[cfg(test)]
    pub(crate) fn from_parts(
        store: LocalSessionStore,
        factory: Arc<dyn ExecutionFactory>,
        monitored: Arc<dyn StepExecutionDriver>,
        identity: String,
    ) -> Result<Self, &'static str> {
        let provider = local_provider(&store, factory.clone(), &identity, monitored.clone())?;
        Ok(Self {
            provider: Arc::new(provider),
            factory,
            store,
            monitored,
            identity,
            temporary: None,
            staged_catalog: None,
            callee_preparer: None,
            native_lifecycle: None,
        })
    }
    pub(crate) fn resolve_definition(
        &self,
        name: &str,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.factory.resolve(name, None)
    }
    pub(crate) async fn launch(
        &self,
        input: ExecuteWorkflowInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.launch_with_options(input, ExecuteWorkflowOptionsInput::default(), controls)
            .await
    }
    pub(crate) async fn launch_inbound(
        &self,
        input: ExecuteWorkflowInput,
        event: TrustedInboundEvent,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let workflow = self.factory.resolve(&input.workflow_name, None)?;
        if event.caller != local_owner().id()
            || event.workflow_id != workflow.definition.authored().id
        {
            return Err(ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Inbound event does not match the local execution".into(),
            });
        }
        self.provider
            .execute_controlled_workflow(&local_owner(), input, Some(event), controls)
            .await
    }
    pub(crate) async fn launch_with_options(
        &self,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        if let Some(preparer) = &self.callee_preparer {
            let execution = preparer.fork(&input.workflow_name).await?;
            let forked = execution
                .callee_preparer
                .as_ref()
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "callee preparation unavailable".into(),
                })?;
            let trusted = execution.factory.resolve(&input.workflow_name, None)?;
            forked.prepare(&trusted.definition).await?;
            return execution
                .provider
                .execute_controlled_workflow_with_options(
                    &local_owner(),
                    input,
                    None,
                    controls,
                    options,
                )
                .await;
        }
        self.provider
            .execute_controlled_workflow_with_options(
                &local_owner(),
                input,
                None,
                controls,
                options,
            )
            .await
    }
    /// Launch an instance owned by the serve host with atomic monitor admission.
    pub(crate) async fn launch_for_serve(
        &self,
        input: ExecuteWorkflowInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let fork = if let Some(preparer) = &self.callee_preparer {
            let execution = preparer.fork(&input.workflow_name).await?;
            let forked = execution
                .callee_preparer
                .as_ref()
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "callee preparation unavailable".into(),
                })?;
            let trusted = execution.factory.resolve(&input.workflow_name, None)?;
            forked.prepare(&trusted.definition).await?;
            Some(execution)
        } else {
            None
        };
        fork.as_ref()
            .unwrap_or(self)
            .provider
            .execute_serve_workflow_with_options(
                &local_owner(),
                input,
                Default::default(),
                controls,
            )
            .await
    }
    pub(crate) async fn run_standalone_node(
        &self,
        input: ExecuteWorkflowInput,
        controls: LaunchControls,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.launch(input, controls).await
    }
    pub(crate) async fn call_workflow(
        &self,
        caller: ResolvedCaller,
        launch: super::request::LocalLaunch,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let super::request::LocalLaunch {
            input,
            controls,
            run,
            host,
        } = launch;
        run.validate()?;
        let fork = if let Some(preparer) = &self.callee_preparer {
            Some(preparer.fork(&input.workflow_name).await?)
        } else {
            None
        };
        let execution = fork.as_ref().unwrap_or(self);
        let factory: Arc<dyn ExecutionFactory> = if let Some(variant) = &host.prompt_variant {
            Arc::new(super::variant::VariantFactory {
                inner: execution.factory.clone(),
                step_id: None,
                variant: variant.clone(),
                monitored_override: None,
            })
        } else {
            execution.factory.clone()
        };
        let target = factory.resolve(&input.workflow_name, None)?;
        if let Some(preparer) = &execution.callee_preparer {
            preparer.prepare(&target.definition).await?;
        }
        let provider = local_provider(
            &execution.store,
            factory,
            &execution.identity,
            execution.monitored.clone(),
        )
        .map_err(|message| ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message: message.into(),
        })?;
        let anchor = provider.open_call_anchor(
            &local_owner(),
            &caller.id,
            &caller.name,
            &target.definition.authored().id,
        )?;
        let result = provider
            .execute_linked_workflow(
                &local_owner(),
                LaunchLineage {
                    session_id: None,
                    parent: Some(anchor.clone()),
                },
                input,
                controls,
            )
            .await;
        match &result {
            Ok(payload) => provider.close_call_anchor(&local_owner(), &anchor, payload)?,
            Err(_) => {
                let _ = self.fail_call_anchor(&anchor);
            }
        }
        result
    }
    fn fail_call_anchor(&self, anchor: &SessionId) -> Result<(), ExecutionRejection> {
        let fail = || ExecutionRejection {
            code: "EXECUTION_FAILED".into(),
            message: "Unable to close call anchor".into(),
        };
        let owner = local_owner();
        let (name, original) = self
            .store
            .store
            .try_load_owned_snapshot(anchor, owner.id())
            .map_err(|_| fail())?
            .ok_or_else(fail)?;
        let generation = format!("call-anchor-close-{}", anchor.as_str());
        let admission = serde_json::json!({});
        noko_store_sqlite::attempt_proof::claim(
            &self.store.store,
            &original,
            owner.id(),
            &name,
            Some(&admission),
            &generation,
        )
        .map_err(|_| fail())?;
        let mut next = original.clone();
        next.status = noko_session::SessionStatus::Failed;
        next.updated_at = noko_clock::Clock::now(&noko_clock::SystemClock);
        let saved = noko_store_sqlite::attempt_proof::save_claimed(
            &self.store.store,
            &original,
            &next,
            owner.id(),
            &generation,
        );
        let released = noko_store_sqlite::attempt_proof::release_reserved(
            &self.store.store,
            anchor,
            owner.id(),
            &generation,
        );
        saved.and(released).map_err(|_| fail())
    }
    /// Launch a preassigned specialist session. P7-17c4 reserves only the ID;
    /// the runner owns snapshot creation and SESSION_CONFLICT triggers recovery.
    #[allow(dead_code)]
    pub(crate) async fn run_reserved(
        &self,
        session_id: SessionId,
        launch: super::request::LocalLaunch,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let super::request::LocalLaunch {
            input,
            controls,
            run,
            host,
        } = launch;
        run.validate()?;
        let fork = if let Some(preparer) = &self.callee_preparer {
            Some(preparer.fork(&input.workflow_name).await?)
        } else {
            None
        };
        let execution = fork.as_ref().unwrap_or(self);
        let (factory, monitored): (Arc<dyn ExecutionFactory>, Arc<dyn StepExecutionDriver>) =
            if let Some(variant) = host.prompt_variant {
                let probe = super::variant::VariantFactory {
                    inner: execution.factory.clone(),
                    step_id: None,
                    variant: variant.clone(),
                    monitored_override: None,
                };
                let trusted = probe.resolve(&input.workflow_name, None)?;
                let validated = noko_workflow::validate::DefaultValidator
                    .validate_with_payloads(
                        trusted.definition.clone(),
                        &trusted.payloads,
                        &noko_workflow::validate::ValidationContext {
                            catalog: &trusted.catalog,
                            actions: &trusted.actions,
                        },
                    )
                    .map_err(|issues| ExecutionRejection {
                        code: "INVALID_EXECUTION".into(),
                        message: issues
                            .iter()
                            .map(|i| format!("{}: {}", i.code, i.message))
                            .collect::<Vec<_>>()
                            .join("; "),
                    })?;
                let rebuilt: Arc<dyn StepExecutionDriver> =
                    Arc::new(probe.monitored_driver(&validated, &trusted.payloads)?);
                (
                    Arc::new(super::variant::VariantFactory {
                        inner: execution.factory.clone(),
                        step_id: None,
                        variant,
                        monitored_override: Some(rebuilt.clone()),
                    }),
                    rebuilt,
                )
            } else {
                (execution.factory.clone(), execution.monitored.clone())
            };
        if let Some(preparer) = &execution.callee_preparer {
            let trusted = factory.resolve(&input.workflow_name, None)?;
            preparer.prepare(&trusted.definition).await?;
        }
        let provider = local_provider(&execution.store, factory, &execution.identity, monitored)
            .map_err(|message| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: message.into(),
            })?;
        provider
            .execute_linked_workflow(
                &local_owner(),
                LaunchLineage {
                    session_id: Some(session_id),
                    parent: None,
                },
                input,
                controls,
            )
            .await
    }
    pub(crate) async fn run_single_step(
        &self,
        input: ExecuteWorkflowInput,
        step_id: &str,
        config: Option<serde_json::Value>,
        controls: LaunchControls,
        host: &super::host_overrides::HostOverrides,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let fork = if let Some(preparer) = &self.callee_preparer {
            Some(preparer.fork(&input.workflow_name).await?)
        } else {
            None
        };
        let execution = fork.as_ref().unwrap_or(self);
        let base_factory: Arc<dyn ExecutionFactory> =
            Arc::new(super::single_step::SingleStepFactory {
                inner: execution.factory.clone(),
                step_id: step_id.to_owned(),
                config,
            });
        let (factory, monitored): (Arc<dyn ExecutionFactory>, Arc<dyn StepExecutionDriver>) =
            if let Some(variant) = &host.prompt_variant {
                let probe = super::variant::VariantFactory {
                    inner: base_factory.clone(),
                    step_id: Some(step_id.to_owned()),
                    variant: variant.clone(),
                    monitored_override: None,
                };
                let trusted = probe.resolve(&input.workflow_name, None)?;
                let validated = noko_workflow::validate::DefaultValidator
                    .validate_with_payloads(
                        trusted.definition.clone(),
                        &trusted.payloads,
                        &noko_workflow::validate::ValidationContext {
                            catalog: &trusted.catalog,
                            actions: &trusted.actions,
                        },
                    )
                    .map_err(|issues| ExecutionRejection {
                        code: "INVALID_EXECUTION".into(),
                        message: issues
                            .iter()
                            .map(|i| format!("{}: {}", i.code, i.message))
                            .collect::<Vec<_>>()
                            .join("; "),
                    })?;
                let rebuilt: Arc<dyn StepExecutionDriver> =
                    Arc::new(probe.monitored_driver(&validated, &trusted.payloads)?);
                (
                    Arc::new(super::variant::VariantFactory {
                        inner: base_factory,
                        step_id: Some(step_id.to_owned()),
                        variant: variant.clone(),
                        monitored_override: Some(rebuilt.clone()),
                    }),
                    rebuilt,
                )
            } else {
                (base_factory, execution.monitored.clone())
            };
        if let Some(preparer) = &execution.callee_preparer {
            let trusted = factory.resolve(&input.workflow_name, None)?;
            preparer.prepare(&trusted.definition).await?;
        }
        let provider = local_provider(&execution.store, factory, &execution.identity, monitored)
            .map_err(|message| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: message.into(),
            })?;
        provider
            .execute_controlled_workflow(&local_owner(), input, None, controls)
            .await
    }
    pub(crate) async fn resume_with_overrides(
        &self,
        input: ResumeSessionInput,
        overrides: LocalResumeOverrides,
        controls: LaunchControls,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        // The retry and budget routes end in a rerun or an extension that
        // carries no acknowledgement, so naming one there would be ignored.
        if !overrides.acknowledge_interrupted.is_empty()
            && (overrides.retry_failed_step || overrides.max_steps.is_some())
        {
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: "acknowledging an interrupted execution cannot be combined with \
                          retrying a failed step or extending the step budget"
                    .into(),
            });
        }
        if overrides.retry_failed_step || overrides.max_steps.is_some() {
            let id = SessionId::new(&input.session_id).map_err(|_| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Invalid session".into(),
            })?;
            let snapshot = self
                .snapshot(&id)
                .map_err(|_| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Session unavailable".into(),
                })?
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Session unavailable".into(),
                })?;
            if !overrides.retry_failed_step
                && snapshot.failure_kind == Some(noko_session::FailureKind::MaxStepsExceeded)
            {
                let max_steps = overrides
                    .max_steps
                    .and_then(|n| u64::try_from(n).ok())
                    .filter(|n| *n > 0)
                    .ok_or_else(|| ExecutionRejection {
                        code: "UNSUPPORTED_OVERRIDE".into(),
                        message: "max steps must be a positive budget extension".into(),
                    })?;
                if snapshot.workflow_id.as_str() != input.workflow_id {
                    return Err(ExecutionRejection {
                        code: "INVALID_EXECUTION".into(),
                        message: "Session unavailable".into(),
                    });
                }
                self.store
                    .store
                    .extend_exhausted_step_budget(&id, local_owner().id(), &snapshot, max_steps)
                    .map_err(|_| ExecutionRejection {
                        code: "UNSUPPORTED_OVERRIDE".into(),
                        message: "session budget could not be extended".into(),
                    })?;
                return self.resume(input, controls).await;
            }
            if snapshot.status == noko_session::SessionStatus::Failed {
                let step = if overrides.retry_failed_step {
                    snapshot
                        .executions
                        .iter()
                        .rev()
                        .find(|e| e.status == noko_session::ExecutionStatus::Failed)
                        .map(|e| e.step_id.to_string())
                } else {
                    snapshot.current_step_id.map(|s| s.to_string())
                };
                let step_id = step.ok_or_else(|| ExecutionRejection {
                    code: "UNSUPPORTED_OVERRIDE".into(),
                    message: "session has no failed step".into(),
                })?;
                return self
                    .rerun_with_options(
                        RerunSessionInput {
                            workflow_id: input.workflow_id,
                            session_id: input.session_id,
                            step_id,
                            manager_session_id: input.manager_session_id,
                        },
                        RerunSessionOptionsInput {
                            preserve_history: Some(true),
                            max_steps: overrides.max_steps,
                        },
                    )
                    .await;
            }
            let message = if overrides.retry_failed_step {
                "session has no failed step"
            } else {
                "admitted step budget of a live session is immutable"
            };
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: message.into(),
            });
        }
        self.resume_acknowledged(input, overrides.acknowledge_interrupted, controls)
            .await
    }
    pub(crate) async fn resume(
        &self,
        input: ResumeSessionInput,
        controls: LaunchControls,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_acknowledged(input, Vec::new(), controls).await
    }
    async fn resume_acknowledged(
        &self,
        input: ResumeSessionInput,
        acknowledged: Vec<String>,
        controls: LaunchControls,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let fork = self.prepare_session(&input.session_id, true).await?;
        fork.as_ref()
            .unwrap_or(self)
            .provider
            .resume_with_options_controlled(
                &local_owner(),
                input,
                noko_graphql::execution::ResumeSessionOptionsInput {
                    acknowledge_interrupted_executions: Some(acknowledged),
                },
                controls,
            )
            .await
    }
    #[cfg(test)]
    pub(crate) async fn stop(
        &self,
        workflow_id: &str,
        session_id: &SessionId,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.provider
            .stop_session(
                &local_owner(),
                noko_graphql::execution::StopSessionInput {
                    workflow_id: workflow_id.into(),
                    session_id: session_id.to_string(),
                    reason: None,
                    manager_session_id: None,
                },
            )
            .await
    }
    #[cfg(test)]
    pub(crate) async fn rerun(
        &self,
        input: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.rerun_with_options(input, RerunSessionOptionsInput::default())
            .await
    }
    pub(crate) async fn rerun_with_options(
        &self,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        // A rerun creates a session, so its callee graph is admitted strictly.
        let fork = self.prepare_session(&input.session_id, false).await?;
        fork.as_ref()
            .unwrap_or(self)
            .provider
            .rerun_session_with_options(&local_owner(), input, options)
            .await
    }
    pub(crate) async fn continue_session(
        &self,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        let fork = self.prepare_session(&input.session_id, true).await?;
        fork.as_ref()
            .unwrap_or(self)
            .provider
            .continue_session(&local_owner(), input)
            .await
    }
    async fn prepare_session(
        &self,
        session_id: &str,
        best_effort: bool,
    ) -> Result<Option<LocalExecution>, ExecutionRejection> {
        let Some(preparer) = &self.callee_preparer else {
            return Ok(None);
        };
        let unavailable = || ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message: "Unable to prepare session execution".into(),
        };
        let id = SessionId::new(session_id).map_err(|_| unavailable())?;
        let (name, _) = self
            .store
            .store
            .try_load_owned_snapshot(&id, local_owner().id())
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        let execution = preparer.fork(&name).await?;
        let trusted = execution.factory.resolve(&name, None)?;
        let forked = execution.callee_preparer.as_ref().ok_or_else(unavailable)?;
        if best_effort {
            forked.prepare_resume(&trusted.definition).await?;
        } else {
            forked.prepare(&trusted.definition).await?;
        }
        Ok(Some(execution))
    }
    pub(crate) fn snapshot(
        &self,
        session: &SessionId,
    ) -> Result<Option<SessionSnapshot>, StoreError> {
        self.store
            .store
            .try_load_owned_snapshot(session, local_owner().id())
            .map(|entry| entry.map(|(_, snapshot)| snapshot))
    }
}
