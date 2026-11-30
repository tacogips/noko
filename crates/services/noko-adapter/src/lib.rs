//! Host adapters for workflow node execution.

mod agent;
mod execution;
mod native;
mod native_binding;
mod observed;
mod permission;
mod scenario;

pub use agent::AgentBackend;
pub use execution::{AgentAdapter, AgentHostConfig};
pub use native::{NativeAdapter, NativeHostConfig, NativeLifecycle};
pub use native_binding::bind_native_node;
pub use scenario::{ScenarioAdapter, ScenarioHostConfig};

#[cfg(test)]
mod runtime_tests;

/// Workflow plugin resolution and execution.
pub mod workflow_plugin;

/// Canonical X workflow command projection.
pub mod x_workflow;

pub mod write_intent;
