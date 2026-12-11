//! Strict Linux Bubblewrap launch using a dedicated classic BPF descriptor.

#[cfg(any(target_os = "linux", test))]
mod command;
mod resolver_trust;
#[cfg(any(target_os = "linux", test))]
mod seccomp;
#[cfg(test)]
mod tests;

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use crate::{HostPaths, SandboxError, SandboxPolicy};

pub use resolver_trust::{parse_login_defs_uid_min, set_system_uid_min};

#[cfg(target_os = "linux")]
pub(crate) use command::{prepare as prepare_invocation, prepare_browser};

/// A Bubblewrap policy or subprocess failure.
#[derive(Debug, thiserror::Error)]
pub enum BubblewrapError {
    #[error(transparent)]
    Policy(#[from] SandboxError),
    #[error("confined subprocess failed")]
    Process(#[source] ProcrunError),
}

/// Minimum upstream Bubblewrap version with verified descriptor mounts.
pub const BUBBLEWRAP_REQUIRED_VERSION: &str = "0.13.1";

/// True when `bwrap --version` output names a Bubblewrap that meets
/// [`BUBBLEWRAP_REQUIRED_VERSION`]. Shared by the backend probe and `noko doctor`.
#[must_use]
pub fn bubblewrap_version_is_supported(version_output: &[u8]) -> bool {
    let Some(version) = std::str::from_utf8(version_output)
        .ok()
        .and_then(|line| line.trim().strip_prefix("bubblewrap "))
    else {
        return false;
    };
    let mut fields = version.split('.').map(str::parse::<u32>);
    match (fields.next(), fields.next(), fields.next(), fields.next()) {
        (Some(Ok(major)), Some(Ok(minor)), Some(Ok(patch)), None) => {
            (major, minor, patch) >= (0, 13, 1)
        }
        _ => false,
    }
}

/// Denial for a Bubblewrap that lacks verified descriptor mounts (D-P11-BWRAP-VERSION).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) const VERSION_REQUIREMENT: &str = "Bubblewrap 0.13.1 or later is required for verified \
descriptor mounts: install upstream Bubblewrap 0.13.1 or later, or use the container sandbox \
backend (--backend container / sandbox.backend \"container\")";

fn denied(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}

/// Revalidate host bindings and launch directly through a trusted Linux
/// Bubblewrap binary. Setup failures never dispatch the requested program alone.
pub async fn run_bubblewrap(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, BubblewrapError> {
    run_bubblewrap_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        crate::PluginRootAccess::Writable,
    )
    .await
}

/// Launch a general command with only explicitly granted writable paths.
pub async fn run_bubblewrap_explicit_writes(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, BubblewrapError> {
    run_bubblewrap_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        crate::PluginRootAccess::ExplicitWrites,
    )
    .await
}

/// Launch with a read-only working directory; explicitly granted writable paths remain bounded.
pub async fn run_bubblewrap_read_only(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, BubblewrapError> {
    run_bubblewrap_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        crate::PluginRootAccess::ReadOnly,
    )
    .await
}

async fn run_bubblewrap_with_access(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    access: crate::PluginRootAccess,
) -> Result<RunResult, BubblewrapError> {
    #[cfg(target_os = "linux")]
    {
        let (invocation, _) = prepare_invocation(policy, host, command, access)?;
        verify_backend(&invocation, runner, &cancel).await?;
        runner
            .run(invocation, cancel)
            .await
            .map_err(|error| match error {
                ProcrunError::Launch(_) => denied("could not launch the Bubblewrap backend").into(),
                error => BubblewrapError::Process(error),
            })
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (policy, host, command, runner, cancel, access);
        Err(denied("Bubblewrap requires Linux").into())
    }
}

#[cfg(target_os = "linux")]
pub(crate) fn verify_backend<'a>(
    invocation: &CommandSpec,
    runner: &'a dyn ProcessRunner,
    cancel: &'a CancellationToken,
) -> impl std::future::Future<Output = Result<(), BubblewrapError>> + Send + use<'a> {
    // Build the probe before the returned future starts: CommandSpec holds a
    // non-Sync stdin stream, so a reference to it must not live across an await.
    let mut capability = CommandSpec::new(&invocation.path);
    capability.args.push("--version".to_owned());
    capability.inherit_env = false;
    capability.output_limit = Some(4096);
    capability.deadline = std::time::SystemTime::now()
        .checked_add(std::time::Duration::from_secs(2))
        .map(Into::into);
    if let Some(deadline) = invocation.deadline {
        capability.deadline = Some(
            capability
                .deadline
                .map_or(deadline, |probe| probe.min(deadline)),
        );
    }
    verify_backend_probe(capability, runner, cancel)
}

#[cfg(target_os = "linux")]
async fn verify_backend_probe(
    capability: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<(), BubblewrapError> {
    let version = runner
        .run(capability, cancel.clone())
        .await
        .map_err(|error| match error {
            ProcrunError::Launch(_) => denied("could not launch the Bubblewrap backend").into(),
            error => BubblewrapError::Process(error),
        })?;
    // Upstream v0.13.1 has both descriptor mount identity verification and
    // descriptor-relative destination setup. Older pathname binds cannot
    // enforce the admission-to-mount handoff.
    if version.exit_code != 0
        || version.truncated
        || !command::supports_identity_mounts(&version.stdout)
    {
        return Err(denied(VERSION_REQUIREMENT).into());
    }
    Ok(())
}
