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
mod tests {
    use super::*;
    use noko_clock::SystemClock;
    use noko_session::{Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError};
    use noko_workflow::model::WorkflowDefinition;
    use serde_json::json;

    #[path = "predicates.rs"]
    mod predicates;

    impl noko_runner::dispatch::MonitoredStdioExecutor for Unused {
        fn execute_stdio_monitored<'a>(
            &'a self,
            _: &'a noko_session::NodePayload,
            _: &'a noko_runner::dispatch::AttemptExecutionContext,
        ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
            unreachable!()
        }
    }

    fn workflow(source: Value) -> ValidatedWorkflow {
        ValidatedWorkflow {
            definition: WorkflowDefinition::materialize(serde_json::from_value(source).unwrap())
                .unwrap(),
            steps: vec![],
            dynamic_child_step_budget: None,
        }
    }

    #[test]
    fn native_host_default_rejects_unqualified_lookup() {
        struct Host;
        impl NativeHost for Host {
            fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
                panic!("legacy lookup was not explicitly enabled")
            }
            #[cfg(target_os = "linux")]
            fn linux_broker(
                &self,
                _: &NodeId,
            ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
                panic!("legacy broker lookup was not explicitly enabled")
            }
            #[cfg(target_os = "macos")]
            fn apple_admission(
                &self,
                _: &NodeId,
            ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection>
            {
                panic!("legacy admission lookup was not explicitly enabled")
            }
        }
        assert!(
            Host.inputs_for_workflow(
                &WorkflowId::new("workflow").unwrap(),
                &NodeId::new("node").unwrap(),
            )
            .is_err()
        );
        #[cfg(target_os = "linux")]
        assert!(
            Host.linux_broker_for_workflow(
                &WorkflowId::new("workflow").unwrap(),
                &NodeId::new("node").unwrap()
            )
            .unwrap()
            .is_none()
        );
        #[cfg(target_os = "macos")]
        assert!(
            Host.apple_admission_for_workflow(
                &WorkflowId::new("workflow").unwrap(),
                &NodeId::new("node").unwrap()
            )
            .unwrap()
            .is_none()
        );
    }

    #[test]
    fn native_bind_passes_each_executing_workflow_to_host() {
        struct WorkflowHost;
        impl NativeHost for WorkflowHost {
            fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
                panic!("unqualified lookup must not be used")
            }
            fn inputs_for_workflow(
                &self,
                workflow: &WorkflowId,
                _: &NodeId,
            ) -> Result<NativeInputs, ExecutionRejection> {
                Err(ExecutionRejection {
                    code: "FIXTURE".into(),
                    message: workflow.to_string(),
                })
            }
        }
        let id = NodeId::new("n").unwrap();
        let payload = json!({"nodeType":"container"});
        let payloads = NodePayloads::from([(id.clone(), payload.clone())]);
        let factory = NativeDispatchFactory::new(Arc::new(Unused), Arc::new(WorkflowHost));
        for name in ["first", "second"] {
            let flow = workflow(json!({"id":name,"nodes":[{"id":"n","kind":"container"}]}));
            let monitored = MonitoredDriver {
                nodes: [(
                    id.clone(),
                    noko_runner::runner::dispatch::MonitoredConfig {
                        kind: MonitoredKind::Stdio {
                            executor: Arc::new(Unused),
                            policies: Default::default(),
                            policy_input: Default::default(),
                        },
                        payload: noko_session::NodePayload {
                            input: payload.clone(),
                            tool_policy: noko_session::ToolPolicy {
                                preset: noko_session::ToolPolicyPreset::Default,
                            },
                        },
                        stall: noko_workflow::model::policy::resolve_stall_recovery(
                            None, None, None, None,
                        ),
                        deadline: None,
                        teardown_timeout: std::time::Duration::from_secs(1),
                    },
                )]
                .into(),
                clock: Arc::new(SystemClock),
                receipt: Arc::new(Unused),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: Arc::new(Unused),
            };
            let error = factory
                .bind(std::slice::from_ref(&id), &flow, &payloads, monitored)
                .err()
                .unwrap();
            assert_eq!(error.message, name);
        }
    }

    #[test]
    fn selects_only_direct_container_routes_and_requires_their_effective_payloads() {
        let workflow = workflow(json!({"id":"test","nodes":[
            {"id":"c", "kind":"container"},
            {"id":"cmd", "kind":"command"},
            {"id":"other", "kind":"projection"}
        ]}));
        let c = NodeId::new("c").unwrap();
        let cmd = NodeId::new("cmd").unwrap();
        let mut payloads = NodePayloads::new();
        assert!(native_nodes(&workflow, &payloads).is_err());
        payloads.insert(c.clone(), json!({"nodeType":"container"}));
        assert_eq!(native_nodes(&workflow, &payloads).unwrap(), vec![c.clone()]);
        payloads.insert(
            cmd.clone(),
            json!({"nodeType":"command", "sandbox":{"backend":"container"}}),
        );
        assert_eq!(
            native_nodes(&workflow, &payloads).unwrap(),
            vec![c.clone(), cmd.clone()]
        );
        payloads.insert(cmd, json!({"nodeType":"command"}));
        assert_eq!(native_nodes(&workflow, &payloads).unwrap(), vec![c]);
    }

    #[test]
    fn registry_selects_only_resolved_container_payloads() {
        let workflow = workflow(json!({
            "id":"test",
            "nodeRegistry":[
                {"id":"registry", "kind":"task", "nodeFile":"nodes/registry.json"},
                {"id":"optional", "kind":"task", "nodeFile":"nodes/optional.json"}
            ],
            "steps":[{"id":"run", "nodeId":"registry"}]
        }));
        let id = NodeId::new("registry").unwrap();
        let payloads = NodePayloads::from([(id.clone(), json!({"nodeType":"container"}))]);
        assert_eq!(
            native_nodes(&workflow, &payloads).unwrap(),
            vec![id.clone()]
        );
        // D-P11-BUNDLE-CMD: a command payload is selected only when its sandbox
        // backend is container. Host command payloads stay refused (P7-11).
        let command = json!({"nodeType":"command", "sandbox":{"backend":"container"}});
        let payloads = NodePayloads::from([(id.clone(), command)]);
        assert_eq!(
            native_nodes(&workflow, &payloads).unwrap(),
            vec![id.clone()]
        );
        let host = NodePayloads::from([(id.clone(), json!({"nodeType":"command"}))]);
        assert!(native_nodes(&workflow, &host).unwrap().is_empty());
        for payload in [
            json!({"nodeType":"command", "sandbox":{"container":{}}}),
            json!({"nodeType":"agent", "sandbox":{"backend":"container"}}),
        ] {
            let payloads = NodePayloads::from([(id.clone(), payload)]);
            assert!(native_nodes(&workflow, &payloads).is_err());
        }
        let payloads = NodePayloads::from([(id, json!({"nodeType":"agent"}))]);
        assert!(native_nodes(&workflow, &payloads).unwrap().is_empty());
    }

    #[test]
    fn direct_agent_container_sandbox_fails_before_base_dispatch() {
        let factory = NativeDispatchFactory::new(Arc::new(Unused), Arc::new(Unused));
        let workflow = workflow(json!({"id":"test","nodes":[{"id":"agent","kind":"agent"}]}));
        let payloads = NodePayloads::from([(
            NodeId::new("agent").unwrap(),
            json!({"nodeType":"agent", "sandbox":{"backend":"container"}}),
        )]);
        assert!(factory.driver(&workflow, &payloads).is_err());
        assert!(factory.monitored_driver(&workflow, &payloads).is_err());

        let authored = self::workflow(json!({"id":"test","nodes":[
            {"id":"agent","kind":"agent","sandbox":{"backend":"container"}}
        ]}));
        assert!(factory.driver(&authored, &NodePayloads::new()).is_err());
    }

    #[test]
    fn base_driver_is_untouched_for_ordinary_nodes_and_explicit_conflicts_fail() {
        let base = Arc::new(BaseFactory(Arc::new(Unused)));
        let factory = NativeDispatchFactory::new(base.clone(), Arc::new(Unused));
        let ordinary = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"projection"}]}));
        let accepted = factory.driver(&ordinary, &NodePayloads::new()).unwrap();
        assert!(Arc::ptr_eq(&accepted.monitored, &base.0));

        let container = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"container"}]}));
        let payloads =
            NodePayloads::from([(NodeId::new("n").unwrap(), json!({"nodeType":"container"}))]);
        let error = factory.driver(&container, &payloads).err().unwrap();
        assert_eq!(error.code, "INVALID_EXECUTION");
    }

    struct Unused;

    impl noko_runner::dispatch::BackendEventReceipt for Unused {
        fn persist<'a>(
            &'a self,
            _: &'a noko_runner::dispatch::ObservedBackendEvent,
        ) -> noko_session::AdapterFuture<'a, ()> {
            unreachable!()
        }
    }

    impl noko_runner::runner::fanout::external::ExternalCalleeResolver for Unused {
        fn resolve(
            &self,
            _: &noko_runner::runner::fanout::external::CalleeRequest<'_>,
        ) -> Result<
            noko_runner::runner::fanout::external::CalleeDefinition,
            noko_runner::runner::fanout::external::CalleeResolutionError,
        > {
            unreachable!()
        }
        fn validation_context(&self) -> noko_workflow::validate::ValidationContext<'_> {
            unreachable!()
        }
        fn driver(
            &self,
            _: &noko_runner::preflight::ValidatedRun,
            _: &NodePayloads,
        ) -> Result<
            Arc<dyn StepExecutionDriver>,
            noko_runner::runner::fanout::external::CalleeResolutionError,
        > {
            unreachable!()
        }
    }

    #[test]
    fn max_concurrency_caps_fanout_wave() {
        use std::os::unix::fs::PermissionsExt;
        let leaf = || MonitoredDriver {
            nodes: Default::default(),
            clock: Arc::new(SystemClock),
            receipt: Arc::new(Unused),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Unused),
        };
        static BASE: std::sync::OnceLock<
            noko_runner::runner::fanout::external::WithExternalCallees<MonitoredDriver>,
        > = std::sync::OnceLock::new();
        let base =
            BASE.get_or_init(
                || noko_runner::runner::fanout::external::WithExternalCallees {
                    inner: leaf(),
                    resolver: Arc::new(Unused),
                },
            );
        assert!(base.external_callees().is_some());
        let routes = NativeMonitoredRoutes {
            nodes: Default::default(),
            base: Arc::new(super::super::launch::launch_overrides::CappedDriver {
                inner: base,
                cap: 4,
            }),
            native: leaf(),
        };
        let workflow = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"projection"}]}));
        let dispatch = BaseFactory(Arc::new(routes))
            .driver(&workflow, &NodePayloads::new())
            .unwrap();
        let root = std::env::temp_dir().join(format!("noko-wrapper-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
        );
        let witness = super::super::route_witness::WitnessDriver {
            driver: &dispatch,
            external_callees: None,
            registration: None,
            factory: &Unused,
            store: &store,
            owner: "test",
            gather: None,
            fanout_cap: None,
            limits: Default::default(),
        };
        assert!(witness.external_callees().is_some());
        assert_eq!(witness.max_fanout_concurrency(), 4);
        let capped_witness = super::super::route_witness::WitnessDriver {
            fanout_cap: Some(1),
            ..witness
        };
        assert_eq!(capped_witness.max_fanout_concurrency(), 1);
        let capped = super::super::launch::launch_overrides::CappedDriver {
            inner: &dispatch,
            cap: 1,
        };
        assert!(capped.external_callees().is_some());
        assert_eq!(capped.max_fanout_concurrency(), 1);
        let uncapped = super::super::launch::launch_overrides::CappedDriver {
            inner: &dispatch,
            cap: usize::MAX,
        };
        assert_eq!(uncapped.max_fanout_concurrency(), 4);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }

    impl NativeHost for Unused {
        fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
            unreachable!("no native node may be bound")
        }
    }

    impl ExecutionFactory for Unused {
        fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
            unreachable!("test uses a prevalidated workflow")
        }

        fn driver(
            &self,
            _: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<DispatchDriver, ExecutionRejection> {
            unreachable!("unsupported node must not reach the base factory")
        }

        fn monitored_driver(
            &self,
            _: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<MonitoredDriver, ExecutionRejection> {
            unreachable!("unsupported node must not reach the base factory")
        }
    }

    struct BaseFactory(Arc<dyn StepExecutionDriver>);

    impl ExecutionFactory for BaseFactory {
        fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
            unreachable!("test uses a prevalidated workflow")
        }

        fn driver(
            &self,
            workflow: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<DispatchDriver, ExecutionRejection> {
            Ok(DispatchDriver {
                workflow: Arc::new(workflow.clone()),
                nodes: [(NodeId::new("n").unwrap(), DispatchNode::Projection)].into(),
                monitored: self.0.clone(),
                clock: Arc::new(SystemClock),
                output: Arc::new(Unused),
                plugin_resolver: None,
                plugin_executor: None,
                projector: Arc::new(Unused),
                distributed: None,
            })
        }

        fn monitored_driver(
            &self,
            _: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<MonitoredDriver, ExecutionRejection> {
            unreachable!("the ordinary and explicit conflicting routes must not be replaced")
        }
    }

    impl AttachmentProjector for Unused {
        fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
            unreachable!()
        }
    }

    impl MonitoredOutput for Unused {
        fn validate_and_stage(
            &self,
            _: &ValidatedStep,
            _: Value,
        ) -> Result<StagedStepOutput, String> {
            unreachable!()
        }

        fn publish(
            &self,
            _: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            unreachable!()
        }
    }

    impl StepExecutionDriver for Unused {
        fn external_callees(
            &self,
        ) -> Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver> {
            Some(self)
        }
        fn max_fanout_concurrency(&self) -> usize {
            3
        }
        fn execute_and_validate<'a>(
            &'a self,
            _: &'a ValidatedStep,
            _: &'a SessionSnapshot,
            _: &'a ExecutionId,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            unreachable!()
        }

        fn publish(
            &self,
            _: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            unreachable!()
        }
    }
}

#[cfg(test)]
#[path = "native_dispatch/stall_tests.rs"]
mod stall_tests;
