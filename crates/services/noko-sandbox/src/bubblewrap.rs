//! Strict Linux Bubblewrap launch using a dedicated classic BPF descriptor.

#[cfg(any(target_os = "linux", test))]
mod command;
#[cfg(any(target_os = "linux", test))]
mod seccomp;
#[cfg(test)]
mod tests;

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use crate::{HostPaths, SandboxError, SandboxPolicy};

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
pub(crate) async fn verify_backend(
    invocation: &CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<(), BubblewrapError> {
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
        return Err(
            denied("install Bubblewrap 0.13.1 or later for verified descriptor mounts").into(),
        );
    }
    Ok(())
}
