//! Host-selected sandbox configuration and container inventory.

#![forbid(unsafe_code)]

mod grant_name;
mod guest;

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
pub mod container_storage;
mod credentials;
pub mod image_build;
#[cfg(target_os = "linux")]
pub mod mount_broker;
#[cfg(target_os = "linux")]
pub mod mount_stage;
mod plugin_command;
mod plugin_launch;
#[cfg(unix)]
pub mod plugin_projection;
mod policy;
mod registry;
pub use registry::CgroupManager;
mod seatbelt;
mod stdio_limits;
pub mod worker;
mod workflow;

pub use admission::{AdmissionError, AdmissionLease, AdmissionPool};
#[cfg(unix)]
pub use apple_artifacts::{AppleArtifact, AppleArtifactCopies, AppleArtifactSet};
pub use browser::{
    BrowserLaunch, BrowserLaunchError, BrowserStage, BrowserStageCreateError, BrowserStageParent,
    spawn_browser_bridge,
};
pub use bubblewrap::{
    BUBBLEWRAP_REQUIRED_VERSION, BubblewrapError, bubblewrap_version_is_supported,
    parse_login_defs_uid_min, run_bubblewrap, run_bubblewrap_explicit_writes,
    run_bubblewrap_read_only, set_system_uid_min,
};
pub use container::{
    ContainerError, ContainerInventory, ContainerRuntime, ContainerSelection, ContainerTarget,
    ResolvedContainer,
};
#[cfg(target_os = "macos")]
pub use container_run::AppleRecoveryReport;
pub use container_run::{
    AppleAdmissionError, AppleCliConfig, AppleContainerAdmission, ContainerLimits, HostOs,
    MountStagingCustody, OciRunError, ToolContainerProfile, ToolImage, ToolInvocation,
    UnverifiedContainer, VerifiedAppleCli, container_runtime_admitted, default_launch,
    inspect_tool_container, mountless_route_admitted, run_mountless_container, run_tool_container,
    run_workflow_container, run_workflow_container_admitted,
};
pub use credentials::{CredentialFileMode, CredentialProjection, ProjectedCredential};
pub use guest::{
    DEFAULT_DOCKER_ENDPOINT, GuestSettings, container_node_settings, engine_arguments,
};
#[cfg(target_os = "macos")]
pub use plugin_command::StagedExecutable;
pub use plugin_command::{PreparedPluginCommandLaunch, prepare_plugin_command_launch};
pub use plugin_launch::{
    PluginLineSink, PluginRootAccess, PluginStreamOutput, PreparedPluginLaunch, StreamFraming,
    StreamRunResult, prepare_plugin_launch,
};
pub use policy::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxError, SandboxIpcProfile, SandboxPolicy,
    ValidatedPolicy, granted_environment_name_allowed, validate_sandbox_policy,
};
pub use registry::{
    ContainerRegistry, ContainerRegistryStore, DefaultContainerOverrides, DefaultSelection,
    DefaultView, EnvMap, ProfileView, REGISTRY_FILE,
};
pub use seatbelt::{
    SeatbeltError, render_seatbelt_profile, run_seatbelt, run_seatbelt_explicit_writes,
    run_seatbelt_read_only,
};
pub use stdio_limits::{
    MAX_STDIO_INPUT, MAX_STDIO_STDERR, MAX_STDIO_STDOUT, MAX_STDIO_TOTAL, StdioLimits,
};
pub use workflow::{WorkflowContainer, WorkflowContainerError};

/// The exact bridge script admitted by the sandbox and staged by callers.
pub const BROWSER_BRIDGE_SCRIPT: &str = include_str!("browser.py");
