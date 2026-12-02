//! Prepared, read-only plugin commands without host IPC credentials.

use std::{collections::BTreeSet, path::PathBuf, sync::Arc};

use noko_fsafe::{FileInfo, Identity};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, StreamKind};
use tokio_util::sync::CancellationToken;

use crate::{
    HostPaths, NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxError, SandboxIpcProfile,
    SandboxPolicy,
    plugin_launch::{path_info, prepare_confined, require_executable, same_binding},
    policy::validate_with_working_access,
};

type OutputCallback = Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>;

const COMMAND_ENVIRONMENT: &[&str] = &[
    "NOKO_PLUGIN_ID",
    "NOKO_PLUGIN_ROOT",
    "NOKO_PLUGIN_CONFIG_DIR",
    "NOKO_PLUGIN_STATE_DIR",
];
const FORBIDDEN: &[&str] = &[
    "NOKO_PLUGIN_AUTH_TOKEN",
    "NOKO_SOCKET_PATH",
    "NOKO_API_URL",
    "NOKO_BIN_PATH",
];

/// A verified plugin command with no host IPC capability or bearer.
#[must_use]
pub struct PreparedPluginCommandLaunch {
    command: CommandSpec,
    bindings: Vec<(PathBuf, FileInfo)>,
    executable: PathBuf,
    executable_identity: Identity,
}

/// Admit and probe a read-only, network-denied plugin command.
pub async fn prepare_plugin_command_launch(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    executable_identity: Identity,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<PreparedPluginCommandLaunch, SandboxError> {
    if policy.ipc != SandboxIpcProfile::GeneralCommand
        || policy.network != NetworkPolicy::Denied
        || !policy.credential_paths.is_empty()
        || !(policy.backend == SandboxBackend::Auto
            || matches!(
                (policy.backend, std::env::consts::OS),
                (SandboxBackend::Seatbelt, "macos") | (SandboxBackend::Bubblewrap, "linux")
            ))
        || !command.extra_files.is_empty()
        || command
            .stdin
            .as_ref()
            .is_some_and(|stdin| stdin.len() > 8 * 1024 * 1024)
        || policy
            .environment
            .keys()
            .any(|key| FORBIDDEN.contains(&key.as_str()))
    {
        return Err(SandboxError::PolicyBlocked("invalid plugin command policy"));
    }
    let validated = validate_with_working_access(policy, host, PluginRootAccess::ReadOnly)?;
    if validated.plugin_socket().is_some() {
        return Err(SandboxError::PolicyBlocked("plugin command cannot use IPC"));
    }
    let (command, bindings, executable, executable_identity) = prepare_confined(
        policy,
        host,
        command,
        PluginRootAccess::ReadOnly,
        executable_identity,
        runner,
        cancel,
        SandboxIpcProfile::GeneralCommand,
    )
    .await?;
    Ok(PreparedPluginCommandLaunch {
        command,
        bindings,
        executable,
        executable_identity,
    })
}

impl PreparedPluginCommandLaunch {
    /// Revalidate bindings and launch with only explicitly permitted host environment.
    pub async fn run_with_command_environment(
        mut self,
        host_env: Vec<(String, String)>,
        output: Option<OutputCallback>,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<RunResult, ProcrunError> {
        if cancel.is_cancelled() {
            return Err(ProcrunError::Cancelled);
        }
        require_executable(&self.executable, self.executable_identity).map_err(|_| {
            ProcrunError::InvalidCommand("prepared plugin executable changed".into())
        })?;
        for (path, expected) in &self.bindings {
            if !path_info(path).is_ok_and(|info| same_binding(info, *expected)) {
                return Err(ProcrunError::InvalidCommand(
                    "prepared plugin sandbox binding changed".into(),
                ));
            }
        }
        inject_environment(&mut self.command, host_env)?;
        self.command.on_chunk = output;
        self.command.on_line = None;
        runner.run(self.command, cancel).await
    }
}

fn inject_environment(
    command: &mut CommandSpec,
    host_env: Vec<(String, String)>,
) -> Result<(), ProcrunError> {
    let mut names = BTreeSet::new();
    for (key, value) in &host_env {
        if !COMMAND_ENVIRONMENT.contains(&key.as_str())
            || !names.insert(key)
            || key.contains('\0')
            || value.contains('\0')
            || command.env.iter().any(|(existing, _)| existing == key)
        {
            return Err(ProcrunError::InvalidCommand(
                "invalid prepared plugin environment".into(),
            ));
        }
    }
    command.env.extend(host_env);
    Ok(())
}

#[cfg(test)]
mod tests;
