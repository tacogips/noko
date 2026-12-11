//! Catalog-backed dispatch for resolved workflow bundles.
#[cfg(test)]
pub(crate) mod receipt_tests;
use std::{collections::BTreeMap, sync::Arc};

use noko_clock::Clock;
use noko_distributed::model::NodeRequest;
use noko_graphql::execution::{ExecutionFactory, ExecutionRejection, TrustedWorkflow};
use noko_registry::catalog::{Catalog, WorkflowQuery, WorkflowScope};
use noko_runner::{
    dispatch::{
        driver::{DispatchDriver, DispatchNode},
        placed::DistributedNodeExecutor,
    },
    runner::{
        dispatch::{MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::StepExecutionDriver,
    },
};
use noko_session::{AttachmentProjector, PluginExecutor, PluginResolver};
use noko_workflow::{
    agent_node::{default_backend, payload_node_type},
    model::{NodeId, NodeKind, WorkflowDefinition, WorkflowId},
    placement::Placement,
    validate::{NodePayloads, PluginCatalog, ResolvedPluginAction, ValidatedWorkflow},
};
use serde_json::Value;

use super::invalid;

/// Builds monitored routes for a validated workflow.
pub type MonitoredFactory = dyn Fn(&ValidatedWorkflow, &NodePayloads) -> Result<MonitoredDriver, ExecutionRejection>
    + Send
    + Sync;

/// Trusted execution capabilities for inline plugin workflows.
pub struct InlineDispatchPorts {
    pub clock: Arc<dyn Clock>,
    pub monitored: Arc<dyn StepExecutionDriver>,
    /// Concrete monitored routes for native and watchdog composition.
    pub monitored_factory: Option<Arc<MonitoredFactory>>,
    pub output: Arc<dyn MonitoredOutput>,
    pub projector: Arc<dyn AttachmentProjector + Send + Sync>,
    pub plugin_resolver: Option<Arc<dyn PluginResolver>>,
    pub plugin_executor: Option<Arc<dyn PluginExecutor>>,
    pub distributed: Option<Arc<dyn DistributedNodeExecutor>>,
    /// Host-provided plugin inputs, keyed by workflow and node identity.
    pub inputs: BTreeMap<(String, WorkflowId, NodeId), Value>,
}

/// Resolves catalog definitions and builds local or placed plugin dispatch.
pub struct InlineCatalogFactory {
    pub catalog: Arc<Catalog>,
    /// Explicit host-authorized catalog origin and workflow for each request name.
    pub selectors: BTreeMap<String, (String, WorkflowId)>,
    pub plugins: PluginCatalog,
    pub actions: Vec<ResolvedPluginAction>,
    pub max_loop_iterations: u64,
    pub ports: InlineDispatchPorts,
}

/// Host-owned resolution of an instance against an already trusted catalog workflow.
/// The returned lowercase SHA-256 digest must bind the complete effective instance
/// configuration produced by this same resolution, including configuration not
/// projected into the workflow payloads. The provider must reject aliases: the
/// supplied identity is the canonical effective identity persisted for recovery.
pub trait TrustedInstanceProvider: Send + Sync + 'static {
    fn apply(
        &self,
        identity: &str,
        workflow: &mut TrustedWorkflow,
    ) -> Result<String, ExecutionRejection>;
}

/// Adds host-authorized instance resolution to the catalog factory.
pub struct InstanceCatalogFactory {
    pub base: Arc<InlineCatalogFactory>,
    pub instances: Arc<dyn TrustedInstanceProvider>,
}

impl ExecutionFactory for InstanceCatalogFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.resolve_with_instance_digest(name, instance)
            .map(|(workflow, _)| workflow)
    }
    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        let mut workflow = self.base.resolve(name, None)?;
        let mut digest = None;
        if let Some(identity) = instance {
            if identity.is_empty() {
                return Err(invalid());
            }
            digest = Some(self.instances.apply(identity, &mut workflow)?);
        }
        Ok((workflow, digest))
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
    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        self.base.monitored_driver(workflow, payloads)
    }
}

/// Select the registered official Web Collect action for the host catalog.
/// The resolver verifies the registration, manifest, executable and official binding.
pub fn official_web_collect_action(
    stores: &[&noko_plugin::registry::PluginStore],
    admission: &noko_plugin::lifecycle::PluginAdmission,
) -> Result<ResolvedPluginAction, ExecutionRejection> {
    use noko_plugin::resolution::{PluginResolver, ResolvedWorkflowAction};
    let ResolvedWorkflowAction::External(action) = PluginResolver::new(stores, admission)
        .resolve_manifest_action("noko/web-collect")
        .map_err(|_| invalid())?
    else {
        return Err(invalid());
    };
    Ok(ResolvedPluginAction {
        canonical_id: noko_workflow::model::PluginId::new(action.workflow_id())
            .map_err(|_| invalid())?,
        package_id: action.plugin_id().as_str().to_owned(),
        action_name: action.action_name().to_owned(),
        version: action.version(),
        integrity_digest: action.manifest_digest(),
        manifest_root: action.plugin_root().to_owned(),
        entrypoint: action.pinned_executable().to_owned(),
        enabled: true,
    })
}

impl ExecutionFactory for InlineCatalogFactory {
    fn pin_receipt(
        &self,
        operation: &noko_registry::mutable::PinOperation,
    ) -> Result<Option<noko_registry::mutable::PinReceipt>, ExecutionRejection> {
        self.catalog.pin_receipt(operation).map_err(|_| invalid())
    }

    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        // Instance selection is not a catalog origin selector. This narrow
        // implementation does not yet support instance-specific configuration.
        if instance.is_some() {
            return Err(invalid());
        }
        let (origin, expected_id) = self.selectors.get(name).ok_or_else(invalid)?;
        if self
            .selectors
            .values()
            .any(|(other_origin, id)| id == expected_id && other_origin != origin)
        {
            return Err(invalid());
        }
        let query = WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: name.to_owned(),
            origin_id: Some(origin.clone()),
            include_deactivated: false,
        };
        let (entry, bundle) = self
            .catalog
            .load_resolved(&query)
            .map_err(|error| match error {
                noko_registry::catalog::CatalogError::Mutable(
                    noko_registry::mutable::MutableError::WouldBlock,
                ) => ExecutionRejection {
                    code: "EXECUTION_TEMPORARILY_UNAVAILABLE".into(),
                    message: "Workflow catalog is busy; retry execution".into(),
                },
                _ => invalid(),
            })?;
        if entry.candidate.origin_id != *origin || entry.workflow_id != expected_id.as_str() {
            return Err(invalid());
        }
        let mut definition =
            WorkflowDefinition::materialize(bundle.workflow).map_err(|_| invalid())?;
        if let Some(source) = bundle.source_pin {
            definition = definition.with_source_pin(source);
        }
        if let Some(lease) = bundle.pinned_execution {
            definition = definition.with_execution_lease(lease);
        }
        let max_loop_iterations = definition.effective_loop_limit();
        Ok(TrustedWorkflow {
            name: name.to_owned(),
            definition,
            payloads: bundle.node_payloads,
            catalog: self.plugins.clone(),
            actions: self.actions.clone(),
            max_loop_iterations: if self.max_loop_iterations == 0 {
                max_loop_iterations
            } else {
                self.max_loop_iterations
            },
        })
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let source = workflow.definition.authored();
        let mut origins = self
            .selectors
            .values()
            .filter(|(_, id)| id == &source.id)
            .map(|(origin, _)| origin);
        let origin = origins.next().ok_or_else(invalid)?;
        if origins.any(|other| other != origin) {
            return Err(invalid());
        }
        let mut nodes = BTreeMap::new();
        let mut placements = BTreeMap::new();
        for step in &workflow.steps {
            let node = source
                .nodes
                .iter()
                .chain(&source.node_registry)
                .find(|node| node.id == step.step.node_id)
                .ok_or_else(invalid)?;
            let plugin = match &node.kind {
                NodeKind::Plugin(plugin) => Some(plugin),
                NodeKind::Registry(registry) => registry.plugin.as_ref(),
                _ => None,
            };
            let Some(plugin) = plugin else {
                match &node.kind {
                    NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_) => {
                        nodes.insert(node.id.clone(), DispatchNode::Monitored);
                    }
                    NodeKind::Registry(_)
                        if payloads
                            .get(&node.id)
                            .and_then(|payload| {
                                payload_node_type(payload, default_backend(&source.defaults))
                            })
                            .is_some_and(|kind| {
                                matches!(kind, "agent" | "command" | "container")
                            }) =>
                    {
                        nodes.insert(node.id.clone(), DispatchNode::Monitored);
                    }
                    NodeKind::Projection(_) => {
                        nodes.insert(node.id.clone(), DispatchNode::Projection);
                    }
                    _ => return Err(invalid()),
                }
                continue;
            };
            let input = self
                .ports
                .inputs
                .get(&(origin.clone(), source.id.clone(), node.id.clone()))
                .cloned()
                .unwrap_or(Value::Null);
            let placement = step
                .step
                .attributes
                .get("placement")
                .or_else(|| plugin.attributes.get("placement"))
                .or_else(|| source.defaults.attributes.get("placement"));
            if let Some(previous) = placements.get(&node.id) {
                if previous != &placement.cloned() {
                    return Err(invalid());
                }
                continue;
            }
            placements.insert(node.id.clone(), placement.cloned());
            let dispatch = match placement {
                None | Some(Value::Null) => DispatchNode::Plugin {
                    input,
                    attachments: vec![],
                },
                Some(Value::String(s)) if s == "local" => DispatchNode::Plugin {
                    input,
                    attachments: vec![],
                },
                Some(value) if value.is_object() => {
                    let placement: Placement =
                        serde_json::from_value(value.clone()).map_err(|_| invalid())?;
                    noko_workflow::placement::validate_placement(&placement)
                        .map_err(|_| invalid())?;
                    if self.ports.distributed.is_none() {
                        return Err(invalid());
                    }
                    let version = plugin
                        .attributes
                        .get("version")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    let integrity_digest = plugin
                        .attributes
                        .get("integrityDigest")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    let exports = placement.exports.clone();
                    DispatchNode::Placed {
                        request: Box::new(NodeRequest {
                            execution_key: String::new(),
                            placement,
                            node_kind: node.kind.clone(),
                            plugin_id: Some(plugin.plugin_id.clone()),
                            preflight_plugin_target: None,
                            version,
                            integrity_digest,
                            input,
                            exports,
                        }),
                        deadline: None,
                    }
                }
                _ => return Err(invalid()),
            };
            nodes.insert(node.id.clone(), dispatch);
        }
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes,
            monitored: self.ports.monitored.clone(),
            output: self.ports.output.clone(),
            clock: self.ports.clock.clone(),
            plugin_resolver: self.ports.plugin_resolver.clone(),
            plugin_executor: self.ports.plugin_executor.clone(),
            projector: self.ports.projector.clone(),
            distributed: self.ports.distributed.clone(),
        })
    }
    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        let monitored =
            self.ports.monitored_factory.as_ref().ok_or_else(invalid)?(workflow, payloads)?;
        let source = workflow.definition.authored();
        for step in &workflow.steps {
            let node = source
                .nodes
                .iter()
                .chain(&source.node_registry)
                .find(|node| node.id == step.step.node_id)
                .ok_or_else(invalid)?;
            let NodeKind::Registry(registry) = &node.kind else {
                continue;
            };
            if registry.plugin.is_some() {
                continue;
            }
            let Some(payload) = payloads.get(&node.id) else {
                continue;
            };
            if payload.get("nodeType").and_then(Value::as_str) != Some("container") {
                continue;
            }
            let config = monitored.nodes.get(&node.id).ok_or_else(invalid)?;
            if config.payload.input != *payload
                || !matches!(&config.kind, MonitoredKind::Stdio { .. })
            {
                return Err(invalid());
            }
        }
        Ok(monitored)
    }
}

/// Enrich selected catalog workflows from the host-owned plugin registry.
pub(super) struct CatalogPluginPolicy {
    pub base: Arc<dyn ExecutionFactory>,
    pub stores: Vec<Arc<noko_plugin::registry::PluginStore>>,
    pub admission: Arc<
        dyn Fn() -> Result<noko_plugin::lifecycle::PluginAdmission, ExecutionRejection>
            + Send
            + Sync,
    >,
}
impl ExecutionFactory for CatalogPluginPolicy {
    fn pin_receipt(
        &self,
        operation: &noko_registry::mutable::PinOperation,
    ) -> Result<Option<noko_registry::mutable::PinReceipt>, ExecutionRejection> {
        self.base.pin_receipt(operation)
    }
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.resolve_with_instance_digest(name, instance)
            .map(|(trusted, _)| trusted)
    }
    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        let (mut trusted, digest) = self.base.resolve_with_instance_digest(name, instance)?;
        let source = trusted.definition.authored();
        let uses_web = source
            .nodes
            .iter()
            .chain(&source.node_registry)
            .any(|node| {
                let plugin = match &node.kind {
                    NodeKind::Plugin(plugin) => Some(plugin),
                    NodeKind::Registry(registry) => registry.plugin.as_ref(),
                    _ => None,
                };
                plugin.is_some_and(|plugin| plugin.plugin_id.as_str() == "noko/web-collect")
            });
        if uses_web {
            let admission = (self.admission)()?;
            let stores: Vec<_> = self.stores.iter().map(Arc::as_ref).collect();
            let selected = official_web_collect_action(&stores, &admission)?;
            trusted.actions.retain(|action| {
                action.canonical_id.as_str() != "noko/web-collect"
                    && !(action.package_id == "web" && action.action_name == "collect")
            });
            trusted.actions.push(selected);
        }
        Ok((trusted, digest))
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.base.driver(workflow, payloads)
    }
    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        self.base.monitored_driver(workflow, payloads)
    }
}
