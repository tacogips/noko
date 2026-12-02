//! Server-owned native policy and lifecycle bindings.
use std::{collections::BTreeMap, sync::Arc};

use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_graphql::execution::{ExecutionRejection, NativeHost, NativeInputs};
use noko_sandbox::{ContainerInventory, EnvMap, HostPaths, SandboxPolicy};
use noko_workflow::model::NodeId;

use super::invalid;

/// Explicit host-provisioned bindings, retained for the lifetime of the server.
/// Node identifiers are global within this host; callers must not reuse an ID
/// for nodes with different authority. Each binding receives its own lifecycle;
/// admission pools remain shared and unverified custody is quarantined on drop.
pub struct ServerNativeHost {
    nodes: BTreeMap<NodeId, NativeInputs>,
    #[cfg(target_os = "linux")]
    brokers: BTreeMap<NodeId, Arc<LinuxNodeBroker>>,
    #[cfg(target_os = "macos")]
    apple: Option<Arc<noko_sandbox::AppleContainerAdmission>>,
}

impl ServerNativeHost {
    #[must_use]
    pub fn new(nodes: BTreeMap<NodeId, NativeInputs>) -> Self {
        Self {
            nodes,
            #[cfg(target_os = "linux")]
            brokers: BTreeMap::new(),
            #[cfg(target_os = "macos")]
            apple: None,
        }
    }

    /// Build bindings from owner-provisioned node authority and host inventory.
    /// Inventory and environment are trusted inputs, never workflow data.
    #[must_use]
    pub fn from_host_config(
        nodes: BTreeMap<NodeId, NativeHostConfig>,
        inventory: ContainerInventory,
        environment: EnvMap,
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
                            environment: environment.clone(),
                        },
                    )
                })
                .collect(),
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
            if !self.nodes.contains_key(node)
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
}

#[cfg(target_os = "linux")]
mod linux_broker;
#[cfg(target_os = "linux")]
pub use linux_broker::LinuxNodeBroker;

impl NativeHost for ServerNativeHost {
    #[cfg(target_os = "linux")]
    fn linux_broker(
        &self,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        if !self.nodes.contains_key(node) {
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
        if !self.nodes.contains_key(node) {
            return Err(invalid());
        }
        Ok(self.apple.clone())
    }

    fn inputs(&self, node: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        let input = self.nodes.get(node).ok_or_else(invalid)?;
        let config = &input.config;
        let policy = &config.policy;
        let host = &config.host;
        let lifecycle = Arc::new(NativeLifecycle::default());
        // Keep provisioning resources alive through execution and quarantine,
        // without sharing execution admission or custody state between launches.
        lifecycle.retain_resource(Arc::clone(&config.lifecycle));
        Ok(NativeInputs {
            inventory: input.inventory.clone(),
            environment: input.environment.clone(),
            config: NativeHostConfig {
                command: Arc::clone(&config.command),
                policy: SandboxPolicy {
                    backend: policy.backend,
                    ipc: policy.ipc,
                    network: policy.network,
                    working_dir: policy.working_dir.clone(),
                    read_paths: policy.read_paths.clone(),
                    write_paths: policy.write_paths.clone(),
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
}

#[cfg(all(test, target_os = "macos"))]
mod apple_tests;
