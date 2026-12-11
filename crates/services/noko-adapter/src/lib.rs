//! Host adapters for workflow node execution.

mod agent;
mod execution;
mod native;
mod native_binding;
mod observed;
mod permission;
mod scenario;
mod stdio_framing;

pub use agent::AgentBackend;
pub use execution::{AgentAdapter, AgentHostConfig};
#[cfg(target_os = "linux")]
pub use native::{
    LinuxBroker, LinuxBrokerExecution, LinuxBrokerPort, LinuxBrokerReport, NativeBrokerRecovery,
    OwnedLinuxBrokerPort, take_quarantined_native_broker_recovery,
};
pub use native::{
    NativeAdapter, NativeHostConfig, NativeLifecycle, NativeStateLease, create_native_state_lease,
    sweep_native_state,
};
#[cfg(target_os = "macos")]
pub use native_binding::bind_native_node_with_apple_admission;
pub use native_binding::{NativeBindError, bind_native_node};
pub use scenario::{ScenarioAdapter, ScenarioHostConfig};

#[cfg(test)]
mod runtime_tests;

/// Workflow plugin resolution and execution.
pub mod workflow_plugin;

/// Canonical Gmail read workflow command projection.
pub mod gmail_workflow;

/// Canonical Instagram read workflow command projection.
pub mod instagram_workflow;

/// Canonical X workflow command projection.
pub mod x_workflow;

pub mod write_intent;

/// Host-authorized bounded command-result built-in.
pub mod command_result;

/// Official web collector command projection.
pub mod web_workflow;

/// Synchronous Git operations with bounded asynchronous process custody.
pub mod git_process_bridge;

/// Explicitly granted and supervised Git commit host.
pub mod git_commit_host;

/// Supervised, explicitly provisioned Git transport host.
pub mod git_transport_host;
/// Runner-bound supervised Git transport.
pub mod git_transport_port;

/// Host-owned Git transport binding and private receipt reconciliation.
pub mod git_transport;

/// Trusted monitored agent route construction.
pub mod agent_routes;

/// Confined node-worker request execution.
pub mod worker_exec;
