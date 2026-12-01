//! Host-selected sandbox configuration and container inventory.

mod admission;
#[cfg(unix)]
mod apple_artifacts;
pub mod apple_lifecycle;
mod browser;
#[cfg(target_os = "linux")]
pub mod browser_witness;
mod bubblewrap;
mod container;
mod container_run;
mod credentials;
#[cfg(target_os = "linux")]
pub mod mount_broker;
#[cfg(target_os = "linux")]
pub mod mount_stage;
mod plugin_launch;
mod policy;
mod registry;
mod seatbelt;
pub mod worker;
mod workflow;

pub use admission::{AdmissionError, AdmissionLease, AdmissionPool};
#[cfg(unix)]
pub use apple_artifacts::{AppleArtifact, AppleArtifactCopies, AppleArtifactSet};
pub use browser::{
    BrowserLaunch, BrowserLaunchError, BrowserStage, BrowserStageCreateError, BrowserStageParent,
    spawn_browser_bridge,
};
pub use bubblewrap::{BubblewrapError, run_bubblewrap, run_bubblewrap_read_only};
pub use container::{
    ContainerError, ContainerInventory, ContainerRuntime, ContainerSelection, ContainerTarget,
    ResolvedContainer,
};
pub use container_run::{ContainerLimits, OciRunError, run_workflow_container};
pub use credentials::{CredentialFileMode, CredentialProjection, ProjectedCredential};
pub use plugin_launch::{PluginRootAccess, PreparedPluginLaunch, prepare_plugin_launch};
pub use policy::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxError, SandboxIpcProfile, SandboxPolicy,
    ValidatedPolicy, validate_sandbox_policy,
};
pub use registry::{ContainerRegistry, EnvMap, REGISTRY_FILE};
pub use seatbelt::{SeatbeltError, render_seatbelt_profile, run_seatbelt, run_seatbelt_read_only};
pub use workflow::{WorkflowContainer, WorkflowContainerError};

/// The exact bridge script admitted by the sandbox and staged by callers.
pub const BROWSER_BRIDGE_SCRIPT: &str = include_str!("browser.py");
