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

/// Named-instance controls deferred until instance support is available.
#[derive(Default)]
pub(crate) struct LocalRunOverrides {
    pub instance_scope: Option<String>,
    pub save_instance: Option<String>,
}
impl LocalRunOverrides {
    pub(crate) fn validate(&self) -> Result<(), ExecutionRejection> {
        for (set, flag) in [
            (self.instance_scope.is_some(), "--instance-scope"),
            (self.save_instance.is_some(), "--save-instance"),
        ] {
            if set {
                return Err(ExecutionRejection {
                    code: "UNSUPPORTED_OVERRIDE".into(),
                    message: format!("{flag}: named instances are deferred to IMPL-11"),
                });
            }
        }
        Ok(())
    }
}

#[derive(Default)]
pub(crate) struct LocalResumeOverrides {
    pub max_steps: Option<i32>,
    pub retry_failed_step: bool,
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
        let factory: Arc<dyn ExecutionFactory> = if let Some(variant) = host.prompt_variant {
            Arc::new(super::variant::VariantFactory {
                inner: execution.factory.clone(),
                step_id: None,
                variant,
            })
        } else {
            execution.factory.clone()
        };
        if let Some(preparer) = &execution.callee_preparer {
            let trusted = factory.resolve(&input.workflow_name, None)?;
            preparer.prepare(&trusted.definition).await?;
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
        let mut factory: Arc<dyn ExecutionFactory> =
            Arc::new(super::single_step::SingleStepFactory {
                inner: execution.factory.clone(),
                step_id: step_id.to_owned(),
                config,
            });
        if let Some(variant) = &host.prompt_variant {
            factory = Arc::new(super::variant::VariantFactory {
                inner: factory,
                step_id: Some(step_id.to_owned()),
                variant: variant.clone(),
            });
        }
        if let Some(preparer) = &execution.callee_preparer {
            let trusted = factory.resolve(&input.workflow_name, None)?;
            preparer.prepare(&trusted.definition).await?;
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
        self.resume(input, controls).await
    }
    pub(crate) async fn resume(
        &self,
        input: ResumeSessionInput,
        controls: LaunchControls,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let fork = self.prepare_session(&input.session_id, true).await?;
        fork.as_ref()
            .unwrap_or(self)
            .provider
            .resume_controlled(&local_owner(), input, controls)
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
        let fork = self.prepare_session(&input.session_id, true).await?;
        let execution = fork.as_ref().unwrap_or(self);
        if execution.callee_preparer.is_some() {
            let id = SessionId::new(&input.session_id).map_err(|_| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Invalid session".into(),
            })?;
            let (name, _) = execution
                .store
                .store
                .try_load_owned_snapshot(&id, local_owner().id())
                .map_err(|_| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Session unavailable".into(),
                })?
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Session unavailable".into(),
                })?;
            let trusted = execution.factory.resolve(&name, None)?;
            if trusted.definition.transitions().iter().any(|transition| {
                matches!(
                    transition.target,
                    noko_workflow::model::TransitionTarget::Fanout {
                        external_workflow_id: Some(_),
                        ..
                    }
                )
            }) {
                return Err(ExecutionRejection {
                    code: "UNSUPPORTED_RERUN".into(),
                    message: "Rerun of workflows with external fanout is not supported".into(),
                });
            }
        }
        execution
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
