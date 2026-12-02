//! Local-only execution for a host-resolved workflow container.

mod apple;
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
/// CLI admission, staged mounts, and lifecycle cleanup.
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
