#![forbid(unsafe_code)]

//! Server-owned native policy and lifecycle bindings.
use std::{collections::BTreeMap, sync::Arc};

use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_graphql::execution::{ExecutionRejection, NativeHost, NativeInputs};
use noko_sandbox::{ContainerInventory, DefaultContainerOverrides, HostPaths, SandboxPolicy};
use noko_workflow::model::{NodeId, WorkflowId};

use super::invalid;

/// Identifies a native node within its authored workflow.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct NativeNodeKey {
    pub workflow: WorkflowId,
    pub node: NodeId,
}

/// Explicit host-provisioned bindings, retained for the lifetime of the server.
pub struct ServerNativeHost {
    nodes: BTreeMap<NodeId, NativeInputs>,
    qualified_nodes: BTreeMap<NativeNodeKey, NativeInputs>,
    allow_legacy_unqualified_inputs: bool,
    built_images: BTreeMap<NativeNodeKey, String>,
    #[cfg(target_os = "linux")]
    brokers: BTreeMap<NodeId, Arc<LinuxNodeBroker>>,
    #[cfg(target_os = "linux")]
    qualified_brokers: BTreeMap<NativeNodeKey, Arc<LinuxNodeBroker>>,
    #[cfg(target_os = "macos")]
    apple: Option<Arc<noko_sandbox::AppleContainerAdmission>>,
}

impl ServerNativeHost {
    #[must_use]
    pub fn new(nodes: BTreeMap<NodeId, NativeInputs>) -> Self {
        Self {
            nodes,
            qualified_nodes: BTreeMap::new(),
            allow_legacy_unqualified_inputs: false,
            built_images: BTreeMap::new(),
            #[cfg(target_os = "linux")]
            brokers: BTreeMap::new(),
            #[cfg(target_os = "linux")]
            qualified_brokers: BTreeMap::new(),
            #[cfg(target_os = "macos")]
            apple: None,
        }
    }

    /// Opt into unqualified lookup for legacy integrations and test fixtures.
    #[must_use]
    pub fn with_legacy_unqualified_inputs(mut self) -> Self {
        self.allow_legacy_unqualified_inputs = true;
        self
    }

    /// Record the images the host built for nodes that author `container.build`.
    #[must_use]
    pub fn with_built_images(mut self, images: BTreeMap<NativeNodeKey, String>) -> Self {
        self.built_images = images;
        self
    }

    /// Build bindings from owner-provisioned node authority and host inventory.
    /// Inventory and container defaults are trusted inputs, never workflow data.
    #[must_use]
    pub fn from_host_config(
        nodes: BTreeMap<NodeId, NativeHostConfig>,
        inventory: ContainerInventory,
        default_container: DefaultContainerOverrides,
    ) -> Self {
        Self::new(
            nodes
                .into_iter()
                .map(|(id, config)| {
                    (
                        id,
                        NativeInputs {
                            config,
                            inventory: inventory.clone(),
                            default_container: default_container.clone(),
                        },
                    )
                })
                .collect(),
        )
    }
    /// Build workflow-qualified bindings from trusted host configuration.
    #[must_use]
    pub fn from_qualified_host_config(
        nodes: BTreeMap<NativeNodeKey, NativeHostConfig>,
        inventory: ContainerInventory,
        default_container: DefaultContainerOverrides,
    ) -> Self {
        let mut host = Self::new(BTreeMap::new());
        host.qualified_nodes = nodes
            .into_iter()
            .map(|(key, config)| {
                (
                    key,
                    NativeInputs {
                        config,
                        inventory: inventory.clone(),
                        default_container: default_container.clone(),
                    },
                )
            })
            .collect();
        host
    }

    fn unqualified_input(&self, node: &NodeId) -> Result<&NativeInputs, ExecutionRejection> {
        let mut matches = self
            .qualified_nodes
            .iter()
            .filter(|(key, _)| &key.node == node)
            .map(|(_, value)| value);
        let first = self
            .nodes
            .get(node)
            .or_else(|| matches.next())
            .ok_or_else(invalid)?;
        if matches.next().is_some()
            || (self.nodes.contains_key(node)
                && self.qualified_nodes.keys().any(|key| &key.node == node))
        {
            return Err(invalid());
        }
        Ok(first)
    }

    /// Resolve a node against its executing workflow.
    pub fn inputs_for_workflow(
        &self,
        workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<NativeInputs, ExecutionRejection> {
        let key = NativeNodeKey {
            workflow: workflow.clone(),
            node: node.clone(),
        };
        copy_inputs(
            self.qualified_nodes
                .get(&key)
                .or_else(|| {
                    self.allow_legacy_unqualified_inputs
                        .then(|| self.nodes.get(node))
                        .flatten()
                })
                .ok_or_else(invalid)?,
        )
    }

    /// Install the host-provisioned Apple Container admission.
    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn with_apple_admission(
        mut self,
        admission: Arc<noko_sandbox::AppleContainerAdmission>,
    ) -> Self {
        self.apple = Some(admission);
        self
    }

    /// Install only host-provisioned, node-specific Linux broker authorities.
    #[cfg(target_os = "linux")]
    pub fn with_linux_brokers(
        mut self,
        brokers: BTreeMap<NodeId, Arc<LinuxNodeBroker>>,
    ) -> Result<Self, ExecutionRejection> {
        for (node, broker) in &brokers {
            if self.unqualified_input(node).is_err()
                || brokers
                    .iter()
                    .any(|(other, candidate)| other != node && Arc::ptr_eq(broker, candidate))
            {
                return Err(invalid());
            }
        }
        self.brokers = brokers;
        Ok(self)
    }

    /// Install exact workflow and node broker authorities.
    #[cfg(target_os = "linux")]
    pub fn with_qualified_linux_brokers(
        mut self,
        brokers: BTreeMap<NativeNodeKey, Arc<LinuxNodeBroker>>,
    ) -> Result<Self, ExecutionRejection> {
        for (key, broker) in &brokers {
            if !self.qualified_nodes.contains_key(key)
                || brokers
                    .iter()
                    .any(|(other, candidate)| other != key && Arc::ptr_eq(broker, candidate))
            {
                return Err(invalid());
            }
        }
        self.qualified_brokers = brokers;
        Ok(self)
    }
}

#[cfg(target_os = "linux")]
mod linux_broker;
#[cfg(target_os = "linux")]
pub use linux_broker::LinuxNodeBroker;

impl NativeHost for ServerNativeHost {
    fn built_image(&self, workflow: &WorkflowId, node: &NodeId) -> Option<String> {
        self.built_images
            .get(&NativeNodeKey {
                workflow: workflow.clone(),
                node: node.clone(),
            })
            .cloned()
    }

    fn complete_session(&self, session: &noko_session::SessionId) {
        for input in self.nodes.values().chain(self.qualified_nodes.values()) {
            input.config.lifecycle.complete_session(session);
        }
    }
    fn inputs_for_workflow(
        &self,
        workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<NativeInputs, ExecutionRejection> {
        ServerNativeHost::inputs_for_workflow(self, workflow, node)
    }

    #[cfg(target_os = "linux")]
    fn linux_broker_for_workflow(
        &self,
        workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        self.inputs_for_workflow(workflow, node)?;
        let key = NativeNodeKey {
            workflow: workflow.clone(),
            node: node.clone(),
        };
        if let Some(broker) = self.qualified_brokers.get(&key) {
            return broker.bind().map(Some);
        }
        // A legacy broker is keyed only by node. Never bind it if more than
        // one workflow could claim that authority.
        if self.brokers.contains_key(node) {
            self.unqualified_input(node)?;
        }
        self.brokers
            .get(node)
            .map(|broker| broker.bind())
            .transpose()
    }

    #[cfg(target_os = "macos")]
    fn apple_admission_for_workflow(
        &self,
        workflow: &WorkflowId,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection> {
        self.inputs_for_workflow(workflow, node)?;
        Ok(self.apple.clone())
    }

    #[cfg(target_os = "linux")]
    fn linux_broker(
        &self,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        if self.unqualified_input(node).is_err() {
            return Err(invalid());
        }
        self.brokers
            .get(node)
            .map(|broker| broker.bind())
            .transpose()
    }

    #[cfg(target_os = "macos")]
    fn apple_admission(
        &self,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection> {
        if self.unqualified_input(node).is_err() {
            return Err(invalid());
        }
        Ok(self.apple.clone())
    }

    fn inputs(&self, node: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        copy_inputs(self.unqualified_input(node)?)
    }
}

fn copy_inputs(input: &NativeInputs) -> Result<NativeInputs, ExecutionRejection> {
    let config = &input.config;
    let policy = &config.policy;
    let host = &config.host;
    let lifecycle = Arc::new(NativeLifecycle::default());
    // Each launch leases its own run-* state directory under the host base.
    lifecycle.enable_execution_state(host.state_dir.clone());
    // Keep provisioning resources alive through execution and quarantine,
    // without sharing execution admission or custody state between launches.
    lifecycle.retain_resource(Arc::clone(&config.lifecycle));
    Ok(NativeInputs {
        inventory: input.inventory.clone(),
        default_container: input.default_container.clone(),
        config: NativeHostConfig {
            command: Arc::clone(&config.command),
            policy: SandboxPolicy {
                backend: policy.backend,
                ipc: policy.ipc,
                network: policy.network,
                working_dir: policy.working_dir.clone(),
                read_paths: policy.read_paths.clone(),
                write_paths: policy.write_paths.clone(),
                deny_write_paths: policy.deny_write_paths.clone(),
                credential_paths: policy.credential_paths.clone(),
                environment: policy.environment.clone(),
            },
            host: HostPaths {
                app_root: host.app_root.clone(),
                owner_home: host.owner_home.clone(),
                state_dir: host.state_dir.clone(),
            },
            container: config.container.clone(),
            container_limits: config.container_limits,
            pool: Arc::clone(&config.pool),
            weight: config.weight,
            timeout: config.timeout,
            runner: Arc::clone(&config.runner),
            redactor: config.redactor.clone(),
            progress_event: Arc::clone(&config.progress_event),
            lifecycle,
        },
    })
}

#[cfg(all(test, target_os = "macos"))]
mod apple_tests;
