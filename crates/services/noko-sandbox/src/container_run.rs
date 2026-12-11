//! Local-only execution for a host-resolved workflow container.

mod apple;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod desktop;
#[cfg(target_os = "macos")]
pub use apple::AppleRecoveryReport;
#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
#[cfg_attr(target_os = "macos", allow(dead_code))]
pub(crate) mod command;
#[cfg(target_os = "linux")]
mod linux;
pub use apple::{
    AppleAdmissionError, AppleCliConfig, AppleContainerAdmission, MountStagingCustody,
    VerifiedAppleCli,
};
#[cfg(any(target_os = "linux", all(test, unix)))]
mod rootless_detection;
mod tool;
#[cfg(all(test, unix))]
mod tool_tests;
pub use tool::{
    ToolContainerProfile, ToolImage, ToolInvocation, inspect_tool_container, run_tool_container,
};
#[cfg(all(test, unix))]
mod tests;

use std::time::Duration;

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use crate::{
    ContainerRuntime, EnvMap, HostPaths, ResolvedContainer, SandboxBackend, SandboxError,
    SandboxPolicy, WorkflowContainer,
};

/// Host operating system used by the container admission policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostOs {
    Macos,
    Linux,
    Other,
}

impl HostOs {
    /// Detect the operating system of this process.
    #[must_use]
    pub const fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::Macos
        } else if cfg!(target_os = "linux") {
            Self::Linux
        } else {
            Self::Other
        }
    }
}

/// Decide whether a runtime is admitted on the supplied host.
#[must_use]
pub const fn container_runtime_admitted(
    runtime: ContainerRuntime,
    os: HostOs,
    apple_admitted: bool,
) -> bool {
    match (runtime, os) {
        (ContainerRuntime::AppleContainer, HostOs::Macos) => apple_admitted,
        (ContainerRuntime::Docker | ContainerRuntime::Podman, HostOs::Linux) => true,
        _ => false,
    }
}

/// Decide whether the mountless route admits a runtime: Docker on macOS and Docker or
/// Podman on Linux, with zero host bind mounts and no plugin IPC socket. Apple Container
/// is never on this route, and Podman is not admitted on macOS.
#[must_use]
pub const fn mountless_route_admitted(
    runtime: ContainerRuntime,
    os: HostOs,
    host_bind_mounts: usize,
    plugin_ipc: bool,
) -> bool {
    let runtime_ok = matches!(
        (runtime, os),
        (ContainerRuntime::Docker, HostOs::Macos | HostOs::Linux)
            | (ContainerRuntime::Podman, HostOs::Linux)
    );
    runtime_ok && host_bind_mounts == 0 && !plugin_ipc
}

/// Finite resource ceilings for one ephemeral workflow container.
#[derive(Debug, Clone, Copy)]
pub struct ContainerLimits {
    pub memory_mib: u32,
    pub cpus: u8,
    pub pids: u16,
    pub timeout: Duration,
    pub minimum_free_mib: u32,
}

impl Default for ContainerLimits {
    fn default() -> Self {
        Self {
            memory_mib: 512,
            cpus: 1,
            pids: 128,
            timeout: Duration::from_secs(300),
            minimum_free_mib: 1024,
        }
    }
}

impl ContainerLimits {
    /// Apply the runtime storage floor from trusted host configuration. Image
    /// builds and their cache budgets are outside this local-image launch path.
    pub fn from_host_environment(env: &EnvMap) -> Result<Self, SandboxError> {
        let mut limits = Self::default();
        if let Some(value) = env.get("NOKO_CONTAINER_MIN_FREE_MIB") {
            limits.minimum_free_mib = value
                .parse()
                .map_err(|_| blocked("invalid minimum container storage in host configuration"))?;
        }
        limits.validate()?;
        Ok(limits)
    }

    pub(crate) fn validate(self) -> Result<(), SandboxError> {
        if !(64..=32768).contains(&self.memory_mib)
            || !(1..=32).contains(&self.cpus)
            || !(16..=4096).contains(&self.pids)
            || !(Duration::from_secs(1)..=Duration::from_secs(3600)).contains(&self.timeout)
            || !(1..=1_048_576).contains(&self.minimum_free_mib)
        {
            return Err(blocked("invalid container resource ceilings"));
        }
        Ok(())
    }
}

/// Resources whose container shutdown could not be verified. The host must retain
/// this owner while the container lifecycle remains unresolved.
#[cfg(unix)]
#[derive(Debug)]
pub struct UnverifiedContainer {
    pub(crate) name: String,
    pub(crate) pins: noko_procrun::ProcessResources,
}

#[cfg(unix)]
impl UnverifiedContainer {
    /// Name used by the approved local OCI engine for cleanup.
    #[must_use]
    pub fn container_name(&self) -> &str {
        &self.name
    }

    /// Number of pinned source descriptors retained by this owner.
    #[must_use]
    pub fn pinned_sources(&self) -> usize {
        self.pins.descriptors().len()
    }
}

/// OCI launch errors before an admitted worker can execute.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum OciRunError {
    #[error(transparent)]
    Policy(#[from] SandboxError),
    #[error("container process failed")]
    Process(#[source] ProcrunError),
    #[error("could not verify removal of the ephemeral container")]
    Cleanup,
    /// The caller must retain this owner in a fail-stop lifecycle.
    #[cfg(unix)]
    #[error("could not verify removal of the ephemeral container")]
    Unverified(UnverifiedContainer),
}

impl OciRunError {
    /// Exit status reserved for an isolation guard failure.
    #[must_use]
    pub fn exit_code(&self) -> i32 {
        match self {
            Self::Process(ProcrunError::Cancelled) => 130,
            Self::Process(ProcrunError::Timeout) => 124,
            Self::Policy(_) | Self::Process(_) | Self::Cleanup => 125,
            #[cfg(unix)]
            Self::Unverified(_) => 125,
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn cleanup_outcome(
    removal: Result<(), OciRunError>,
    name: String,
    pins: noko_procrun::ProcessResources,
) -> Result<(), OciRunError> {
    match removal {
        Ok(()) => Ok(()),
        Err(_) => Err(OciRunError::Unverified(UnverifiedContainer { name, pins })),
    }
}

/// The client arguments that forcibly remove one container and its anonymous
/// volumes.
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn removal_arguments(runtime: ContainerRuntime, name: &str) -> Vec<String> {
    let mut args: Vec<String> = vec!["rm".into(), "--force".into(), "--volumes".into()];
    if runtime == ContainerRuntime::Podman {
        // Podman otherwise waits ten seconds for a node that ignores SIGTERM,
        // as long as the removal deadline. Docker's forced removal kills at once.
        args.push("--time=0".into());
    }
    args.extend(["--".into(), name.to_owned()]);
    args
}

fn blocked(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}

fn select<'a>(
    decision: &'a WorkflowContainer<'_>,
    policy: &SandboxPolicy,
    limits: ContainerLimits,
) -> Result<&'a ResolvedContainer, SandboxError> {
    if policy.backend != SandboxBackend::Container {
        return Err(blocked("policy does not select an OCI container"));
    }
    limits.validate()?;
    match decision {
        WorkflowContainer::Resolved(resolved) => Ok(resolved),
        WorkflowContainer::LegacyAuto { .. } | WorkflowContainer::LegacyExecution(_) => Err(
            blocked("select a registered container default or a concrete local runtime and image"),
        ),
    }
}

#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
#[cfg_attr(target_os = "macos", allow(dead_code))]
fn require_local(runtime: ContainerRuntime, is_linux: bool) -> Result<(), SandboxError> {
    match runtime {
        ContainerRuntime::AppleContainer => Err(blocked(
            "Apple Container requires verified workload isolation and shutdown",
        )),
        ContainerRuntime::Docker | ContainerRuntime::Podman if !is_linux => Err(blocked(
            "verified OCI bind mounts require a native Linux runtime",
        )),
        ContainerRuntime::Docker | ContainerRuntime::Podman => Ok(()),
    }
}

/// Whether a target asks for nothing beyond the default engine: no selected
/// endpoint and no guest path.
#[must_use]
pub fn default_launch(resolved: &ResolvedContainer) -> bool {
    resolved.guest() == &crate::GuestSettings::default()
        && resolved
            .endpoint()
            .is_none_or(|endpoint| endpoint == crate::DEFAULT_DOCKER_ENDPOINT)
}

/// Launch a resolved Docker or Podman target without any host bind mount, as
/// workflow container nodes do on macOS and, without a host broker, on Linux.
///
/// # Errors
/// A policy that shares a host path, an engine that cannot enforce the limits,
/// an absent image, or a failed launch.
pub async fn run_mountless_container(
    resolved: &ResolvedContainer,
    policy: &SandboxPolicy,
    host: &HostPaths,
    limits: ContainerLimits,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    if policy.backend != SandboxBackend::Container {
        return Err(blocked("policy does not select an OCI container").into());
    }
    limits.validate()?;
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        // Podman is not admitted on macOS; the route itself shares no host path.
        let host_bind_mounts =
            policy.read_paths.len() + policy.write_paths.len() + policy.credential_paths.len();
        let plugin_ipc = policy.ipc != crate::SandboxIpcProfile::GeneralCommand;
        if !mountless_route_admitted(
            resolved.runtime(),
            HostOs::current(),
            host_bind_mounts,
            plugin_ipc,
        ) {
            return Err(if host_bind_mounts > 0 || plugin_ipc {
                blocked(if cfg!(target_os = "macos") {
                    "Docker on macOS shares no host paths; use Apple Container"
                } else {
                    "container nodes without a host broker share no host paths"
                })
            } else {
                blocked("verified OCI bind mounts require a native Linux runtime")
            }
            .into());
        }
        desktop::run(resolved, policy, host, limits, command, runner, cancel).await
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (resolved, host, command, runner, cancel);
        Err(blocked("unsupported container host").into())
    }
}

/// Launch a D22-resolved target with an admitted local image and no build/pull.
/// The caller should drive the future through cooperative cancellation so it
/// can perform bounded removal after an interrupted client operation.
pub async fn run_workflow_container(
    decision: &WorkflowContainer<'_>,
    policy: &SandboxPolicy,
    host: &HostPaths,
    limits: ContainerLimits,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    run_workflow_container_admitted(
        decision, policy, host, limits, command, runner, cancel, None,
    )
    .await
}

/// Launch with an optional Apple admission. Apple runs require verified macOS
/// CLI admission, staged mounts, and lifecycle cleanup. A resolved Docker
/// target on macOS runs without any host bind mount.
#[allow(clippy::too_many_arguments)]
pub async fn run_workflow_container_admitted(
    decision: &WorkflowContainer<'_>,
    policy: &SandboxPolicy,
    host: &HostPaths,
    limits: ContainerLimits,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    apple_admission: Option<&AppleContainerAdmission>,
) -> Result<RunResult, OciRunError> {
    let resolved = select(decision, policy, limits)?;
    // Docker on macOS is a separate, narrower route than the verified
    // runtimes below: it shares no host path with the container.
    #[cfg(target_os = "macos")]
    if resolved.runtime() == ContainerRuntime::Docker {
        return desktop::run(resolved, policy, host, limits, command, runner, cancel).await;
    }
    // The Linux bind-mount launcher honors only the default engine and its
    // own working directory. Other selections take the mountless route.
    #[cfg(target_os = "linux")]
    if resolved.runtime() != ContainerRuntime::AppleContainer
        && (!default_launch(resolved) || !command.path.is_absolute())
    {
        return desktop::run(resolved, policy, host, limits, command, runner, cancel).await;
    }
    if !container_runtime_admitted(
        resolved.runtime(),
        HostOs::current(),
        apple_admission.is_some(),
    ) {
        return Err(blocked(match resolved.runtime() {
            ContainerRuntime::AppleContainer => "Apple Container is not admitted on this host",
            ContainerRuntime::Docker | ContainerRuntime::Podman => {
                "verified OCI bind mounts require a native Linux runtime"
            }
        })
        .into());
    }
    #[cfg(target_os = "linux")]
    {
        linux::run(resolved, policy, host, limits, command, runner, cancel).await
    }
    #[cfg(target_os = "macos")]
    {
        let admission = apple_admission
            .ok_or_else(|| blocked("Apple Container is not admitted on this host"))?;
        apple::launch::run(
            resolved, policy, host, limits, command, runner, cancel, admission,
        )
        .await
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (host, command, runner, cancel);
        Err(blocked("Apple Container is not admitted on this host").into())
    }
}
