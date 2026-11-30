//! Host-supplied native dispatch composition for direct container nodes.

use std::{collections::HashSet, future::Future, pin::Pin, sync::Arc};

use noko_adapter::{NativeHostConfig, bind_native_node};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::{MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{
            PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use noko_sandbox::{ContainerInventory, EnvMap};
use noko_session::{ExecutionId, SessionSnapshot, StepExecution};
use noko_workflow::{
    model::{NodeId, NodeKind, StepId},
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow},
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::{ExecutionFactory, ExecutionRejection, TrustedWorkflow};

/// Trusted, per-identity inputs; request data must not supply these values.
pub struct NativeInputs {
    pub config: NativeHostConfig,
    pub inventory: ContainerInventory,
    pub environment: EnvMap,
}

pub trait NativeHost: Send + Sync + 'static {
    fn inputs(&self, node: &NodeId) -> Result<NativeInputs, ExecutionRejection>;
}

/// Adds native routes while retaining the host factory's catalog and other routes.
pub struct NativeDispatchFactory {
    base: Arc<dyn ExecutionFactory>,
    host: Arc<dyn NativeHost>,
}

impl NativeDispatchFactory {
    #[must_use]
    pub fn new(base: Arc<dyn ExecutionFactory>, host: Arc<dyn NativeHost>) -> Self {
        Self { base, host }
    }

    fn bind(
        &self,
        nodes: &[NodeId],
        payloads: &NodePayloads,
        mut monitored: MonitoredDriver,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        for node_id in nodes {
            let payload = payloads.get(node_id).ok_or_else(invalid)?;
            let config = monitored.nodes.get_mut(node_id).ok_or_else(invalid)?;
            let MonitoredKind::Stdio { executor, .. } = &mut config.kind else {
                return Err(invalid());
            };
            let inputs = self.host.inputs(node_id)?;
            let adapter = bind_native_node(
                payload,
                inputs.config,
                &inputs.environment,
                &inputs.inventory,
            )
            .map_err(|_| invalid())?;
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
        match &node.kind {
            NodeKind::Container(_) if payload_kind == Some("container") => {}
            NodeKind::Command(_)
                if payload_kind == Some("command")
                    && payload_sandbox
                        .and_then(|sandbox| sandbox.get("backend"))
                        .and_then(Value::as_str)
                        == Some("container") => {}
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
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.base.resolve(name, instance)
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
        if nodes.iter().any(|node| {
            driver
                .nodes
                .get(node)
                .is_some_and(|route| !matches!(route, DispatchNode::Monitored))
        }) {
            return Err(invalid());
        }
        let monitored = self.base.monitored_driver(workflow, payloads)?;
        let native = self.bind(&nodes, payloads, monitored)?;
        for node in &nodes {
            driver.nodes.insert(node.clone(), DispatchNode::Monitored);
        }
        driver.monitored = Arc::new(NativeMonitoredRoutes {
            nodes: nodes.into_iter().collect(),
            base: driver.monitored,
            native,
        });
        Ok(driver)
    }

    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        let nodes = native_nodes(workflow, payloads)?;
        let monitored = self.base.monitored_driver(workflow, payloads)?;
        self.bind(&nodes, payloads, monitored)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::SystemClock;
    use noko_session::{Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError};
    use noko_workflow::model::WorkflowDefinition;
    use serde_json::json;

    fn workflow(source: Value) -> ValidatedWorkflow {
        ValidatedWorkflow {
            definition: WorkflowDefinition::materialize(serde_json::from_value(source).unwrap())
                .unwrap(),
            steps: vec![],
            dynamic_child_step_budget: None,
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
    fn authored_registry_rejects_container_requests_even_with_unresolved_neighbors() {
        let workflow = workflow(json!({
            "id":"test",
            "nodeRegistry":[
                {"id":"registry", "kind":"task", "nodeFile":"nodes/registry.json"},
                {"id":"optional", "kind":"task", "nodeFile":"nodes/optional.json"}
            ],
            "steps":[{"id":"run", "nodeId":"registry"}]
        }));
        let id = NodeId::new("registry").unwrap();
        for payload in [
            json!({"nodeType":"container"}),
            json!({"nodeType":"command", "sandbox":{"backend":"container"}}),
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
