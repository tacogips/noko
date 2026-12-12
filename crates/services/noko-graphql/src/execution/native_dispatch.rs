#![forbid(unsafe_code)]

//! Host-supplied native dispatch composition for direct container nodes.

use std::{
    collections::HashSet,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex, Weak},
};

use noko_adapter::{NativeBindError, NativeHostConfig, bind_native_node};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::{MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{
            PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use noko_sandbox::{ContainerInventory, DefaultContainerOverrides};
use noko_session::{ExecutionId, SessionSnapshot, StepExecution};
use noko_workflow::{
    model::{NodeId, NodeKind, StepId, WorkflowId},
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow},
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{ExecutionFactory, ExecutionRejection, TrustedWorkflow};

/// Trusted, per-identity inputs; request data must not supply these values.
pub struct NativeInputs {
    pub config: NativeHostConfig,
    pub inventory: ContainerInventory,
    pub default_container: DefaultContainerOverrides,
}

pub trait NativeHost: Send + Sync + 'static {
    /// Release resources owned by a terminal session.
    fn complete_session(&self, _session: &noko_session::SessionId) {}
    fn inputs(&self, node: &NodeId) -> Result<NativeInputs, ExecutionRejection>;

    /// Opt into unqualified lookup only for legacy hosts and test fixtures.
    fn allow_legacy_unqualified_inputs(&self) -> bool {
        false
    }

    /// Resolve trusted inputs in the context of the executing workflow.
    fn inputs_for_workflow(
        &self,
        _workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<NativeInputs, ExecutionRejection> {
        if self.allow_legacy_unqualified_inputs() {
            self.inputs(node)
        } else {
            Err(invalid())
        }
    }

    /// The local image the host built for a node that authors `container.build`.
    /// Without one, binding rejects the node.
    fn built_image(&self, _workflow: &WorkflowId, _node: &NodeId) -> Option<String> {
        None
    }

    /// Explicit host provision for the selected node's Linux container broker.
    /// A missing broker leaves Linux container dispatch fail-closed.
    #[cfg(target_os = "linux")]
    fn linux_broker(
        &self,
        _node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        Ok(None)
    }
    #[cfg(target_os = "linux")]
    fn linux_broker_for_workflow(
        &self,
        _workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        if self.allow_legacy_unqualified_inputs() {
            self.linux_broker(node)
        } else {
            Ok(None)
        }
    }
    /// Explicit host provision for Apple Container dispatch.
    #[cfg(target_os = "macos")]
    fn apple_admission(
        &self,
        _node: &NodeId,
    ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection> {
        Ok(None)
    }
    #[cfg(target_os = "macos")]
    fn apple_admission_for_workflow(
        &self,
        _workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection> {
        if self.allow_legacy_unqualified_inputs() {
            self.apple_admission(node)
        } else {
            Ok(None)
        }
    }
}

/// Adds native routes while retaining the host factory's catalog and other routes.
pub struct NativeDispatchFactory {
    base: Arc<dyn ExecutionFactory>,
    host: Arc<dyn NativeHost>,
    routes: Mutex<Vec<Weak<NativeMonitoredRoutes>>>,
}

impl NativeDispatchFactory {
    #[must_use]
    pub fn new(base: Arc<dyn ExecutionFactory>, host: Arc<dyn NativeHost>) -> Self {
        Self {
            base,
            host,
            routes: Mutex::new(Vec::new()),
        }
    }

    fn bind(
        &self,
        nodes: &[NodeId],
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        mut monitored: MonitoredDriver,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        for node_id in nodes {
            let payload = payloads.get(node_id).ok_or_else(invalid)?;
            let config = monitored.nodes.get_mut(node_id).ok_or_else(invalid)?;
            if config.payload.input != *payload {
                return Err(invalid());
            }
            let MonitoredKind::Stdio { executor, .. } = &mut config.kind else {
                return Err(invalid());
            };
            let workflow_id = &workflow.definition.authored().id;
            let inputs = self.host.inputs_for_workflow(workflow_id, node_id)?;
            // Bind what provisioning admitted: the built image, if any, and
            // `defaults.containerRuntime` applied.
            let mut provisioned = payload.clone();
            if let Some(tag) = self.host.built_image(workflow_id, node_id) {
                noko_sandbox::image_build::apply_built_image(&mut provisioned, &tag);
            }
            let payload = &noko_workflow::container_defaults::effective_container_payload(
                &workflow.definition.authored().defaults,
                &provisioned,
            )
            .map_err(|message| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message,
            })?;
            #[cfg(target_os = "macos")]
            let admission = self
                .host
                .apple_admission_for_workflow(workflow_id, node_id)?;
            #[cfg(target_os = "macos")]
            let result = match admission {
                Some(admission) => noko_adapter::bind_native_node_with_apple_admission(
                    payload,
                    inputs.config,
                    &inputs.default_container,
                    &inputs.inventory,
                    admission,
                ),
                None => bind_native_node(
                    payload,
                    inputs.config,
                    &inputs.default_container,
                    &inputs.inventory,
                ),
            };
            #[cfg(not(target_os = "macos"))]
            let result = bind_native_node(
                payload,
                inputs.config,
                &inputs.default_container,
                &inputs.inventory,
            );
            let adapter = result.map_err(|error| match error {
                NativeBindError::AppleContainerUnsupported => ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Apple Container is not admitted".into(),
                },
                NativeBindError::ConflictingContainerSelectors => ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "Native node configuration is invalid: the nodeType 'container' \
                              selector conflicts with sandbox.container; set only one"
                        .into(),
                },
                NativeBindError::Invalid(_) => invalid(),
            })?;
            #[cfg(target_os = "linux")]
            let adapter = match self.host.linux_broker_for_workflow(workflow_id, node_id)? {
                Some(broker) => adapter.with_linux_broker(broker),
                None => adapter,
            };
            *executor = Arc::new(adapter);
        }
        Ok(monitored)
    }
}

fn container_sandbox(sandbox: &Value) -> bool {
    sandbox.get("backend").and_then(Value::as_str) == Some("container")
        || sandbox.get("container").is_some()
}

fn authored_container_request(kind: &NodeKind) -> bool {
    let attrs = match kind {
        NodeKind::Container(_) => return true,
        NodeKind::Agent(node) => &node.attributes,
        NodeKind::Command(node) => &node.attributes,
        NodeKind::Plugin(node) => &node.attributes,
        NodeKind::Projection(node) => &node.attributes,
        NodeKind::Sleep(node) => &node.attributes,
        NodeKind::Registry(node) => match &node.plugin {
            Some(plugin) => &plugin.attributes,
            None => &node.attributes,
        },
    };
    attrs.get("sandbox").is_some_and(container_sandbox) || attrs.contains_key("container")
}

fn native_nodes(
    workflow: &ValidatedWorkflow,
    payloads: &NodePayloads,
) -> Result<Vec<NodeId>, ExecutionRejection> {
    let source = workflow.definition.authored();
    let mut seen = HashSet::new();
    let mut nodes = Vec::new();
    // Dispatch resolves a direct declaration ahead of a registry entry with the same ID.
    for node in source.nodes.iter().chain(&source.node_registry) {
        if !seen.insert(&node.id) {
            continue;
        }
        let payload = payloads.get(&node.id);
        let payload_kind = payload
            .and_then(|value| value.get("nodeType"))
            .and_then(Value::as_str);
        let payload_sandbox = payload.and_then(|value| value.get("sandbox"));
        let requests_container = authored_container_request(&node.kind)
            || payload_kind == Some("container")
            || payload_sandbox.is_some_and(container_sandbox)
            || payload.is_some_and(|value| value.get("container").is_some());
        if !requests_container {
            continue;
        }
        // A registry declaration is eligible only for a resolved container
        // payload, or for a command payload whose sandbox backend is container
        // (D-P11-BUNDLE-CMD). The base dispatch and concrete monitored route are
        // checked before binding.
        let container_command =
            payload.is_some_and(noko_workflow::guest_bundle::is_container_command);
        match &node.kind {
            NodeKind::Container(_) if payload_kind == Some("container") => {}
            NodeKind::Registry(registry)
                if registry.plugin.is_none()
                    && (payload_kind == Some("container") || container_command) => {}
            NodeKind::Command(_) if container_command => {}
            _ => return Err(invalid()),
        }
        nodes.push(node.id.clone());
    }
    Ok(nodes)
}

// The base factory may supply a different implementation for ordinary monitored
// nodes. Keep that driver's history, execution and publication on the same route.
struct NativeMonitoredRoutes {
    nodes: HashSet<NodeId>,
    base: Arc<dyn StepExecutionDriver>,
    native: MonitoredDriver,
}

impl NativeMonitoredRoutes {
    fn driver(&self, step: &ValidatedStep) -> &dyn StepExecutionDriver {
        if self.nodes.contains(&step.step.node_id) {
            &self.native
        } else {
            self.base.as_ref()
        }
    }
}

impl StepExecutionDriver for NativeMonitoredRoutes {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.base.end_session_run(session);
        self.native.end_session_run(session);
    }

    fn is_native_route(&self, step: &ValidatedStep) -> bool {
        self.nodes.contains(&step.step.node_id)
    }

    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.base.fanout_workspace_root()
    }

    fn callee_launch_limits(&self) -> noko_runner::runner::execution::CalleeLaunchLimits {
        self.base.callee_launch_limits()
    }

    fn external_callees(
        &self,
    ) -> Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver> {
        self.base.external_callees()
    }

    fn max_fanout_concurrency(&self) -> usize {
        self.base.max_fanout_concurrency()
    }

    // The route that runs a step also owns its timeout contract: a native
    // adapter observes cancellation and proves that its container stopped.
    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.driver(step).supports_step_timeout(step)
    }

    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        self.driver(step)
            .supports_workflow_step_timeout(workflow, step)
    }

    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.driver(step).requires_step_teardown_proof(step)
    }

    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        self.driver(step).history_input(step, snapshot)
    }

    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.driver(step)
            .execute_and_validate(step, snapshot, execution_id, cancel)
    }

    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.driver(step)
            .execute_with_publication(step, snapshot, execution_id, cancel, output)
    }

    fn execute_with_stall_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: Option<&'a dyn MonitoredOutput>,
        policy: &'a noko_workflow::model::policy::ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.driver(step).execute_with_stall_policy(
            step,
            snapshot,
            execution_id,
            cancel,
            output,
            policy,
        )
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.driver(step).publish(step, snapshot, execution)
    }

    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.driver(step).publish_route(step, snapshot, execution)
    }

    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.driver(step).publish_step(step, snapshot, execution)
    }
}

fn invalid() -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: "Native node configuration is invalid".into(),
    }
}

impl ExecutionFactory for NativeDispatchFactory {
    fn artifact_binding(
        &self,
        workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        self.base.artifact_binding(workflow)
    }

    fn complete_session(&self, session: &noko_session::SessionId) {
        self.host.complete_session(session);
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
        let nodes = native_nodes(workflow, payloads)?;
        let mut driver = self.base.driver(workflow, payloads)?;
        if nodes.is_empty() {
            return Ok(driver);
        }
        if nodes
            .iter()
            .any(|node| !matches!(driver.nodes.get(node), Some(DispatchNode::Monitored)))
        {
            return Err(invalid());
        }
        let monitored = self.base.monitored_driver(workflow, payloads)?;
        let native = self.bind(&nodes, workflow, payloads, monitored)?;
        for node in &nodes {
            driver.nodes.insert(node.clone(), DispatchNode::Monitored);
        }
        let routes = Arc::new(NativeMonitoredRoutes {
            nodes: nodes.into_iter().collect(),
            base: driver.monitored,
            native,
        });
        let mut registered = self.routes.lock().map_err(|_| invalid())?;
        registered.retain(|route| route.strong_count() != 0);
        registered.push(Arc::downgrade(&routes));
        driver.monitored = routes;
        Ok(driver)
    }

    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        driver: &Arc<dyn StepExecutionDriver>,
    ) -> bool {
        if dispatch.selects_monitored_driver(step, snapshot, driver) {
            return true;
        }
        // Native adapters are separately bound and never acquire the base driver's authority.
        let Ok(routes) = self.routes.lock() else {
            return false;
        };
        routes.iter().filter_map(Weak::upgrade).any(|route| {
            let wrapped: Arc<dyn StepExecutionDriver> = route.clone();
            Arc::ptr_eq(&dispatch.monitored, &wrapped)
                && !route.nodes.contains(&step.step.node_id)
                && Arc::ptr_eq(&route.base, driver)
                && dispatch.selects_monitored_driver(step, snapshot, &wrapped)
        })
    }

    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        let nodes = native_nodes(workflow, payloads)?;
        let monitored = self.base.monitored_driver(workflow, payloads)?;
        self.bind(&nodes, workflow, payloads, monitored)
    }
}

#[cfg(test)]
#[path = "native_dispatch/tests.rs"]
mod tests;

#[cfg(test)]
#[path = "native_dispatch/stall_tests.rs"]
mod stall_tests;
