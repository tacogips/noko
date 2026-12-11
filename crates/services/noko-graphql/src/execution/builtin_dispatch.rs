//! Per-validated-workflow built-in plugin dispatch composition.
use super::{AuthenticatedOwner, ExecutionFactory, ExecutionRejection, TrustedWorkflow};
use noko_adapter::workflow_plugin::owned::OwnedWorkflowPluginAdapter;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::dispatch::MonitoredDriver,
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, NodeOutcome, PluginAction,
    PluginAuthoredContext, PluginError, PluginEventSink, PluginExecutionRequest, PluginExecutor,
    PluginResolver, ProjectedAttachment, ProjectionError,
};
use noko_workflow::{
    model::WorkflowId,
    plugin::AuthorizedPluginTarget,
    validate::{NodePayloads, ValidatedWorkflow},
};
use std::sync::{Arc, Mutex, Weak};

/// Provides trusted ports for the already validated workflow identity.
pub trait BuiltinDispatchHost: Send + Sync + 'static {
    fn bind(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection>;

    /// Bind using an authenticated execution owner supplied by the host.
    fn bind_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        _owner: &AuthenticatedOwner,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        self.bind(workflow)
    }

    /// Bind a host-supplied event to one execution driver.
    fn bind_for_inbound(
        &self,
        _workflow: &ValidatedWorkflow,
        _owner: &AuthenticatedOwner,
        _event: &super::TrustedInboundEvent,
        _session: &noko_session::SessionId,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        Err(ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message: "Inbound events are unsupported".into(),
        })
    }

    /// Return host-owned artifact bindings for the resolved workflow.
    fn artifact_binding(
        &self,
        _workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        Ok(None)
    }

    /// Host authorization for one pinned Gather route and its protected dispatch identity.
    fn gather_identity(&self, _workflow: &ValidatedWorkflow, _owner: &str) -> Option<String> {
        None
    }

    /// Optional projector restricted to the authorized speech target.
    fn speech_projector(
        &self,
        _workflow: &ValidatedWorkflow,
    ) -> Result<Option<Arc<dyn AttachmentProjector + Send + Sync>>, ExecutionRejection> {
        Ok(None)
    }
    /// Optional projector for host-admitted media artifact references.
    fn media_projector(
        &self,
        _workflow: &ValidatedWorkflow,
    ) -> Result<Option<Arc<dyn AttachmentProjector + Send + Sync>>, ExecutionRejection> {
        Ok(None)
    }
    /// Bind only host-supplied references to admitted media nodes.
    fn bind_media_attachments(
        &self,
        _workflow: &ValidatedWorkflow,
        _driver: &mut DispatchDriver,
    ) -> Result<(), ExecutionRejection> {
        Ok(())
    }
    /// Bind trusted, host-supplied attachment inputs to speech nodes.
    fn bind_speech_attachments(
        &self,
        _workflow: &ValidatedWorkflow,
        _driver: &mut DispatchDriver,
    ) -> Result<(), ExecutionRejection> {
        Ok(())
    }
}

struct AttachmentRoutes {
    speech: Option<Arc<dyn AttachmentProjector + Send + Sync>>,
    media: Option<Arc<dyn AttachmentProjector + Send + Sync>>,
    fallback: Arc<dyn AttachmentProjector + Send + Sync>,
}
impl AttachmentProjector for AttachmentRoutes {
    fn project(&self, attachment: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        self.fallback.project(attachment)
    }
    fn project_for_target(
        &self,
        target: &AuthorizedPluginTarget,
        attachment: &Attachment,
    ) -> Result<ProjectedAttachment, ProjectionError> {
        if matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/speech-to-text")
        {
            return match &self.speech {
                Some(projector) => projector.project(attachment),
                None => self.fallback.project_for_target(target, attachment),
            };
        }
        if matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if matches!(canonical_id.as_str(), "noko/audio-segments" | "noko/video-frames"))
        {
            return match &self.media {
                Some(projector) => projector.project(attachment),
                None => self.fallback.project_for_target(target, attachment),
            };
        }
        self.fallback.project_for_target(target, attachment)
    }
}
/// Decorates an existing factory without changing its non-built-in routes.
pub struct BuiltinDispatchFactory {
    base: Arc<dyn ExecutionFactory>,
    host: Arc<dyn BuiltinDispatchHost>,
    gathers: Mutex<
        Vec<(
            Weak<Routes>,
            noko_workflow::model::WorkflowSourcePin,
            String,
        )>,
    >,
}
impl BuiltinDispatchFactory {
    #[must_use]
    pub fn new(base: Arc<dyn ExecutionFactory>, host: Arc<dyn BuiltinDispatchHost>) -> Self {
        Self {
            base,
            host,
            gathers: Mutex::new(Vec::new()),
        }
    }
}
fn host_target(target: &AuthorizedPluginTarget) -> bool {
    matches!(target, AuthorizedPluginTarget::BuiltIn { .. })
        || matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, .. } if package_id == "web" && action_name == "collect")
}
struct Routes {
    builtin: Arc<OwnedWorkflowPluginAdapter>,
    resolver: Option<Arc<dyn PluginResolver>>,
    executor: Option<Arc<dyn PluginExecutor>>,
}
impl PluginResolver for Routes {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        match target {
            target if host_target(target) => self.builtin.resolve(target),
            _ => match &self.resolver {
                Some(resolver) => resolver.resolve(target),
                None => Ok(PluginAction {
                    target: target.clone(),
                }),
            },
        }
    }
}
impl PluginExecutor for Routes {
    fn git_capability_digest(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
        base: &str,
    ) -> Result<Option<String>, AdapterError> {
        if host_target(target) {
            self.builtin
                .git_capability_digest(workflow_id, target, base)
        } else if let Some(executor) = &self.executor {
            executor.git_capability_digest(workflow_id, target, base)
        } else {
            Ok(None)
        }
    }
    fn execute_git_finalization<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        if host_target(target) {
            self.builtin
                .execute_git_finalization(target, request, authored, context, record)
        } else if let Some(executor) = &self.executor {
            executor.execute_git_finalization(target, request, authored, context, record)
        } else {
            Box::pin(async { Err(AdapterError("Git finalization unsupported".into())) })
        }
    }
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => self
                .builtin
                .execute_for_step(target, request, authored, context),
            _ => match &self.executor {
                Some(executor) => executor.execute_for_step(target, request, authored, context),
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
    ) -> bool {
        host_target(target) && self.builtin.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &AuthorizedPluginTarget,
    ) -> bool {
        host_target(target) && self.builtin.step_teardown_verified(workflow_id, target)
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => self.builtin.execute(target, request),
            _ => match &self.executor {
                Some(executor) => executor.execute(target, request),
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a serde_json::Map<String, serde_json::Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => {
                self.builtin
                    .execute_configured(target, request, configuration)
            }
            _ => match &self.executor {
                Some(executor) => executor.execute_configured(target, request, configuration),
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => {
                self.builtin.execute_authored(target, request, authored)
            }
            _ => match &self.executor {
                Some(executor) => executor.execute_authored(target, request, authored),
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
    fn execute_with_events<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        events: Option<Arc<dyn PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => {
                self.builtin.execute_with_events(target, request, events)
            }
            _ => match &self.executor {
                Some(executor) => executor.execute_with_events(target, request, events),
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        match target {
            target if host_target(target) => {
                self.builtin
                    .execute_for_workflow(target, request, authored, workflow_id)
            }
            _ => match &self.executor {
                Some(executor) => {
                    executor.execute_for_workflow(target, request, authored, workflow_id)
                }
                None => Box::pin(async { Err(AdapterError("plugin unavailable".into())) }),
            },
        }
    }
}
impl ExecutionFactory for BuiltinDispatchFactory {
    fn artifact_binding(
        &self,
        workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        self.host.artifact_binding(workflow)
    }
    fn complete_session(&self, session: &noko_session::SessionId) {
        self.base.complete_session(session);
    }
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.base.resolve(name, instance)
    }
    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        self.base.resolve_with_instance_digest(name, instance)
    }
    fn pin_receipt(
        &self,
        operation: &noko_registry::mutable::PinOperation,
    ) -> Result<Option<noko_registry::mutable::PinReceipt>, ExecutionRejection> {
        self.base.pin_receipt(operation)
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.build_driver(workflow, payloads, None, None, None)
    }
    fn driver_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.build_driver(workflow, payloads, Some(owner), None, None)
    }
    fn driver_for_inbound(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
        event: &super::TrustedInboundEvent,
        session: &noko_session::SessionId,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.build_driver(workflow, payloads, Some(owner), Some(event), Some(session))
    }
    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &noko_session::SessionSnapshot,
        driver: &Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
    ) -> bool {
        self.base
            .selects_registered_driver(dispatch, step, snapshot, driver)
    }
    fn gather_route_witness(
        &self,
        dispatch: &DispatchDriver,
    ) -> Option<super::CatalogGatherRouteWitness> {
        let source = dispatch.workflow.definition.source_pin()?;
        let step = dispatch.workflow.steps.iter().filter(|step| matches!(&step.plugin_target,
            Some(AuthorizedPluginTarget::BuiltIn { canonical_id }) if canonical_id.as_str() == "noko/array-gather"))
            .collect::<Vec<_>>();
        if step.len() != 1 {
            return None;
        }
        let executor = dispatch.plugin_executor.as_ref()?;
        let routes = self.gathers.lock().ok()?;
        let (_, pinned, identity) = routes.iter().find(|(weak, pinned, _)| {
            weak.upgrade().is_some_and(|route| {
                let route: Arc<dyn PluginExecutor> = route;
                Arc::ptr_eq(&route, executor) && pinned == source
            })
        })?;
        let witness = super::CatalogGatherRouteWitness {
            identity: identity.clone(),
            source: pinned.clone(),
            node: step[0].step.node_id.clone(),
            executor: executor.clone(),
        };
        witness.matches(dispatch, step[0]).then_some(witness)
    }
    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        self.base.monitored_driver(workflow, payloads)
    }
}

impl BuiltinDispatchFactory {
    fn build_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: Option<&AuthenticatedOwner>,
        event: Option<&super::TrustedInboundEvent>,
        session: Option<&noko_session::SessionId>,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = self.base.driver(workflow, payloads)?;
        if !workflow.steps.iter().any(|step| {
            matches!(
                driver.nodes.get(&step.step.node_id),
                Some(DispatchNode::Plugin { .. })
            ) && step.plugin_target.as_ref().is_some_and(host_target)
        }) {
            return Ok(driver);
        }
        let builtin = match (owner, event) {
            (Some(owner), Some(event)) => self.host.bind_for_inbound(
                workflow,
                owner,
                event,
                session.ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Session required".into(),
                })?,
            )?,
            (Some(owner), None) => self.host.bind_for_owner(workflow, owner)?,
            (None, None) => self.host.bind(workflow)?,
            (None, Some(_)) => {
                return Err(ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Owner required".into(),
                });
            }
        };
        if builtin.workflow_id != workflow.definition.authored().id
            || driver.workflow.definition.authored().id != workflow.definition.authored().id
        {
            return Err(ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "Workflow identity mismatch".into(),
            });
        }
        let speech = self.host.speech_projector(workflow)?;
        let media = self.host.media_projector(workflow)?;
        if speech.is_some() {
            self.host.bind_speech_attachments(workflow, &mut driver)?;
        }
        if media.is_some() {
            self.host.bind_media_attachments(workflow, &mut driver)?;
        }
        if speech.is_some() || media.is_some() {
            driver.projector = Arc::new(AttachmentRoutes {
                speech,
                media,
                fallback: driver.projector.clone(),
            });
        }
        let routes = Arc::new(Routes {
            builtin: Arc::new(builtin),
            resolver: driver.plugin_resolver.take(),
            executor: driver.plugin_executor.take(),
        });
        if let (Some(owner), Some(source)) = (owner, workflow.definition.source_pin())
            && let Some(identity) = self.host.gather_identity(workflow, owner.as_str())
        {
            self.gathers
                .lock()
                .map_err(|_| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Gather witness unavailable".into(),
                })?
                .push((Arc::downgrade(&routes), source.clone(), identity));
        }
        driver.plugin_resolver = Some(routes.clone());
        driver.plugin_executor = Some(routes);
        Ok(driver)
    }
}
