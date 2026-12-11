//! Workflows called from a claimed Work run.
//!
//! Only the claimed root session holds Work authority and only it can suspend.
//! A `noko/handover-request` inside a called workflow is therefore recorded for
//! the root attempt, and the root suspends at its next step boundary, after the
//! call has returned.

use std::{collections::BTreeMap, sync::Arc};

use noko_graphql::execution::{ExecutionFactory, ExecutionRejection, TrustedWorkflow};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::ValidatedRun,
    runner::{
        dispatch::MonitoredOutput,
        execution::{PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure},
        fanout::external::{
            CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
            WithExternalCallees,
        },
    },
};
use noko_session::{
    AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, PluginExecutor, SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{StepId, TransitionTarget, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{
        NodePayloads, PluginCatalog, ResolvedPluginAction, ValidatedStep, ValidatedWorkflow,
        ValidationContext,
    },
};

use super::handover_request::{WorkHandoverExecutor, is_handover};
use crate::builtin_execution::InlineCatalogFactory;

tokio::task_local! {
    /// The root attempt's handover authority, held only while it is executing.
    pub(super) static ROOT_HANDOVER: Arc<WorkHandoverExecutor>;
}

/// Whether the workflow calls another workflow.
pub(super) fn calls_workflows(workflow: &ValidatedWorkflow) -> bool {
    workflow.definition.transitions().iter().any(|edge| {
        matches!(
            edge.target,
            TransitionTarget::CrossWorkflow { .. }
                | TransitionTarget::Fanout {
                    external_workflow_id: Some(_),
                    ..
                }
        )
    })
}

/// Bind a callee driver to the claimed root's handover authority. A run without
/// that authority behaves exactly as the unbound driver does.
pub fn bind_callee_handover(driver: &mut DispatchDriver) {
    if let Some(fallback) = driver.plugin_executor.take() {
        driver.plugin_executor = Some(Arc::new(CalleeHandover(fallback)));
    }
    driver.output = Arc::new(HandoverRoutes {
        inner: driver.output.clone(),
        claimed_only: true,
    });
}

/// Fallback of the root authority held for callees; it serves handover only.
pub(super) struct NoPlugins;

impl PluginExecutor for NoPlugins {
    fn execute<'a>(
        &'a self,
        _target: &'a AuthorizedPluginTarget,
        _request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "plugin execution unavailable".into(),
            ))
        })
    }
}

struct CalleeHandover(Arc<dyn PluginExecutor>);

impl PluginExecutor for CalleeHandover {
    fn supports_step_timeout(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.0.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.0.step_teardown_verified(id, target)
    }
    fn git_capability_digest(
        &self,
        id: &WorkflowId,
        target: &AuthorizedPluginTarget,
        base: &str,
    ) -> Result<Option<String>, noko_session::AdapterError> {
        self.0.git_capability_digest(id, target, base)
    }
    fn execute_git_finalization<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a noko_session::GitAttemptRecord,
    ) -> AdapterFuture<'a, noko_session::GitFinalizeOutcome> {
        self.0
            .execute_git_finalization(target, request, authored, context, record)
    }
    fn execute_with_events<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        events: Option<Arc<dyn noko_session::PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.execute_with_events(target, request, events)
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.execute(target, request)
    }
    fn execute_for_step<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if is_handover(target)
                && let Ok(root) = ROOT_HANDOVER.try_with(Arc::clone)
            {
                return root
                    .request_from_callee(request, authored, context.step_id)
                    .await;
            }
            self.0
                .execute_for_step(target, request, authored, context)
                .await
        })
    }
}

/// Publication for claimed runs: the handover envelope is sealed by the request
/// record, so it is removed before local routing sees the output.
pub struct HandoverRoutes {
    pub inner: Arc<dyn MonitoredOutput>,
    /// Strip only while a claimed root is executing.
    pub claimed_only: bool,
}

impl HandoverRoutes {
    fn route_output(
        &self,
        step: &ValidatedStep,
        mut output: serde_json::Value,
    ) -> serde_json::Value {
        if (!self.claimed_only || ROOT_HANDOVER.try_with(|_| ()).is_ok())
            && step.plugin_target.as_ref().is_some_and(is_handover)
            && let Some(object) = output.as_object_mut()
        {
            object.remove("handover");
        }
        output
    }
}

impl MonitoredOutput for HandoverRoutes {
    fn validate_and_stage(
        &self,
        step: &ValidatedStep,
        output: serde_json::Value,
    ) -> Result<StagedStepOutput, String> {
        self.inner
            .validate_and_stage(step, self.route_output(step, output))
    }
    fn requires_shared_staging(&self) -> bool {
        self.inner.requires_shared_staging()
    }
    fn validate_in_session(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        output: serde_json::Value,
    ) -> Result<StagedStepOutput, StepFailure> {
        self.inner
            .validate_in_session(step, snapshot, self.route_output(step, output))
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.inner.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.inner.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<noko_runner::runner::execution::StepPublication, String> {
        self.inner.publish_step(step, snapshot, execution)
    }
}

/// Resolve callees among the workflows the host authorized for this catalog.
#[derive(Clone)]
struct FactoryCallees {
    factory: Arc<dyn ExecutionFactory>,
    /// Request name and catalog origin of each authorized workflow.
    names: Arc<BTreeMap<WorkflowId, (String, String)>>,
    plugins: PluginCatalog,
    actions: Vec<ResolvedPluginAction>,
}

impl ExternalCalleeResolver for FactoryCallees {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        let (name, origin) = self
            .names
            .get(request.callee_workflow_id)
            .ok_or(CalleeResolutionError::Unknown)?;
        let trusted = self
            .factory
            .resolve(name, None)
            .map_err(|rejection| CalleeResolutionError::Invalid(rejection.message))?;
        Ok(CalleeDefinition {
            definition: trusted.definition,
            payloads: trusted.payloads,
            authority: format!("catalog:{origin}"),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.plugins,
            actions: &self.actions,
        }
    }
    fn driver(
        &self,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        let driver = self
            .factory
            .driver(&run.workflow, payloads)
            .map_err(|rejection| CalleeResolutionError::Driver(rejection.message))?;
        let mut driver = local_driver(driver, payloads)
            .map_err(|rejection| CalleeResolutionError::Driver(rejection.message))?;
        bind_callee_handover(&mut driver);
        Ok(Arc::new(WithExternalCallees {
            inner: driver,
            resolver: Arc::new(self.clone()),
        }))
    }
}

/// A call publishes through local routes, which cannot carry placed nodes.
pub(super) fn local_driver(
    driver: DispatchDriver,
    payloads: &NodePayloads,
) -> Result<DispatchDriver, ExecutionRejection> {
    let rejected = |message: &str| ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: message.into(),
    };
    if driver
        .nodes
        .values()
        .any(|node| matches!(node, DispatchNode::Placed { .. }))
    {
        return Err(rejected("Local dispatch required"));
    }
    driver
        .with_local_routes(payloads)
        .map_err(|_| rejected("Local publication is not supported"))
}

struct CalleeFactory {
    base: Arc<dyn ExecutionFactory>,
    callees: FactoryCallees,
}

/// Let claimed runs of `base` call the workflows `catalog` authorizes.
#[must_use]
pub fn with_catalog_callees(
    base: Arc<dyn ExecutionFactory>,
    catalog: &InlineCatalogFactory,
) -> Arc<dyn ExecutionFactory> {
    let names = catalog
        .selectors
        .iter()
        .map(|(name, (origin, id))| (id.clone(), (name.clone(), origin.clone())))
        .collect();
    Arc::new(CalleeFactory {
        callees: FactoryCallees {
            factory: base.clone(),
            names: Arc::new(names),
            plugins: catalog.plugins.clone(),
            actions: catalog.actions.clone(),
        },
        base,
    })
}

impl ExecutionFactory for CalleeFactory {
    fn claimed_callees(&self) -> Option<Arc<dyn ExternalCalleeResolver>> {
        Some(Arc::new(self.callees.clone()))
    }
    fn artifact_binding(
        &self,
        workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        self.base.artifact_binding(workflow)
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
        self.base.driver(workflow, payloads)
    }
}
