//! Prepared plugin confinement with a separate host credential handoff.

mod stream;
pub use stream::{PluginLineSink, PluginStreamOutput, StreamFraming, StreamRunResult};

use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use noko_fsafe::{FileInfo, FileKind, Identity, Root, current_euid};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use crate::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxError, SandboxIpcProfile, SandboxPolicy,
    ValidatedPolicy, policy::validate_with_working_access, seatbelt::PinnedBuildHook,
};

const TOKEN: &str = "NOKO_PLUGIN_AUTH_TOKEN";
pub(crate) const HOST_ENVIRONMENT: &[&str] = &[
    "NOKO_BIN_PATH",
    "NOKO_API_URL",
    "NOKO_PLUGIN_ID",
    "NOKO_PLUGIN_ROOT",
    "NOKO_PLUGIN_CONFIG_DIR",
    "NOKO_PLUGIN_STATE_DIR",
    "NOKO_PLUGIN_EVENT_JSON",
    "NOKO_WORKFLOW_WORKING_DIR",
    "NOKO_ARTIFACT_DIR",
    "NOKO_PLUGIN_ALLOWED_READ_ROOTS",
];

/// Host-selected access to the admitted plugin working directory.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginRootAccess {
    ReadOnly,
    /// General commands grant only explicitly requested writable paths.
    ExplicitWrites,
    /// For host-verified private staging used by an install or update hook.
    Writable,
}

/// Token-free preparation of one verified plugin command. Its fields are kept
/// private so callers cannot modify mounts, capabilities, or the backend.
#[must_use]
pub struct PreparedPluginLaunch {
    command: CommandSpec,
    bindings: Vec<(PathBuf, FileInfo)>,
    executable: PathBuf,
    executable_identity: Identity,
    allow_api_url: bool,
}

impl PreparedPluginLaunch {
    /// Recheck prepared host bindings, then inject the host's plugin-only
    /// environment and one invocation bearer for the confined child.
    pub async fn run_with_plugin_environment(
        mut self,
        host_env: Vec<(String, String)>,
        bearer: &str,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<RunResult, ProcrunError> {
        if cancel.is_cancelled() {
            return Err(ProcrunError::Cancelled);
        }
        self.recheck()?;
        inject_environment(&mut self.command, host_env, bearer, self.allow_api_url)?;
        runner.run(self.command, cancel).await
    }
    fn recheck(&self) -> Result<(), ProcrunError> {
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
        Ok(())
    }
}

/// Verify the real local isolation backend using a token-free inert command.
/// The caller must keep any verified build staging capability alive until
/// the prepared invocation terminates.
pub async fn prepare_plugin_launch(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
    executable_identity: Identity,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<PreparedPluginLaunch, SandboxError> {
    let (command, bindings, executable, executable_identity) = prepare_confined(
        policy,
        host,
        command,
        access,
        executable_identity,
        runner,
        cancel,
        SandboxIpcProfile::PluginIpc,
    )
    .await?;
    Ok(PreparedPluginLaunch {
        command,
        bindings,
        executable,
        executable_identity,
        allow_api_url: policy.network == NetworkPolicy::EgressAllowed,
    })
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn prepare_confined(
    policy: &SandboxPolicy,
    host: &HostPaths,
    mut command: CommandSpec,
    access: PluginRootAccess,
    executable_identity: Identity,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    expected_ipc: SandboxIpcProfile,
) -> Result<(CommandSpec, Vec<(PathBuf, FileInfo)>, PathBuf, Identity), SandboxError> {
    if policy.ipc != expected_ipc || cancel.is_cancelled() {
        return Err(blocked(
            "plugin isolation was not requested or was cancelled",
        ));
    }
    if !matches!(policy.backend, SandboxBackend::Auto)
        && !matches!(
            (policy.backend, std::env::consts::OS),
            (SandboxBackend::Seatbelt, "macos") | (SandboxBackend::Bubblewrap, "linux")
        )
    {
        return Err(blocked("no supported local backend for plugin isolation"));
    }
    let executable = command.path.clone();
    require_executable(&executable, executable_identity)?;
    let initial = validate_with_working_access(policy, host, access)?;
    if access == PluginRootAccess::Writable {
        let cwd = path_info(initial.working_dir())?;
        if cwd.kind != FileKind::Directory || cwd.uid != current_euid() || cwd.mode & 0o777 != 0o700
        {
            return Err(blocked(
                "plugin build working directory must be private staging",
            ));
        }
    }

    let mut probe = CommandSpec::new("/usr/bin/true");
    probe.inherit_env = false;
    probe.output_limit = Some(4096);
    probe.deadline = SystemTime::now()
        .checked_add(Duration::from_secs(2))
        .map(Into::into);
    if let Some(deadline) = command.deadline {
        probe.deadline = Some(probe.deadline.map_or(deadline, |probe| probe.min(deadline)));
    }
    // The inert probe runs a system binary and never needs the build exception.
    let (mut probe, probed_policy) = prepare_backend(policy, host, probe, access, None)?;
    let backend = probe.path.clone();
    let backend_info = path_info(&backend)?;
    probe.env.clear();
    #[cfg(target_os = "linux")]
    crate::bubblewrap::verify_backend(&probe, runner, &cancel)
        .await
        .map_err(|_| blocked("trusted Bubblewrap backend is unavailable"))?;
    let result = runner
        .run(probe, cancel.clone())
        .await
        .map_err(|_| blocked("token-free plugin confinement probe failed"))?;
    if result.exit_code != 0 || result.truncated || result.signaled || cancel.is_cancelled() {
        return Err(blocked("token-free plugin confinement probe failed"));
    }

    require_executable(&executable, executable_identity)?;
    // Plugin output is captured and sanitized by the supervisor before it is
    // returned. A live output callback would bypass that sanitation.
    command.on_line = None;
    command.on_chunk = None;
    let build_hook = pinned_build_hook(access, expected_ipc, &executable, executable_identity);
    let (command, admitted) = prepare_backend(policy, host, command, access, build_hook)?;
    let paths = binding_paths(&admitted);
    if paths != binding_paths(&probed_policy)
        || command.path != backend
        || !same_binding(path_info(&backend)?, backend_info)
    {
        return Err(blocked(
            "plugin sandbox changed after the confinement probe",
        ));
    }
    let mut bindings = vec![(backend, backend_info)];
    for path in paths {
        let expected = admitted
            .mount_identity(path)
            .ok_or_else(|| blocked("plugin sandbox binding is unavailable"))?;
        if initial
            .mount_identity(path)
            .is_some_and(|identity| identity != expected)
        {
            return Err(blocked("plugin sandbox binding changed during preparation"));
        }
        let info = path_info(path)?;
        if probed_policy.mount_identity(path) != Some(expected) || info.identity != expected {
            return Err(blocked(
                "plugin sandbox changed after the confinement probe",
            ));
        }
        bindings.push((path.to_owned(), info));
    }
    Ok((command, bindings, executable, executable_identity))
}

/// Only a plugin IPC launch into writable staging, whose working directory
/// [`prepare_confined`] requires to be private, may run its pinned executable
/// from a writable path.
fn pinned_build_hook(
    access: PluginRootAccess,
    ipc: SandboxIpcProfile,
    path: &Path,
    identity: Identity,
) -> Option<PinnedBuildHook<'_>> {
    (access == PluginRootAccess::Writable && ipc == SandboxIpcProfile::PluginIpc)
        .then_some(PinnedBuildHook { path, identity })
}

fn prepare_backend(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
    build_hook: Option<PinnedBuildHook<'_>>,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    #[cfg(target_os = "macos")]
    {
        crate::seatbelt::prepare_with_build_hook(policy, host, command, access, build_hook)
    }
    #[cfg(target_os = "linux")]
    {
        // Bubblewrap mounts need no per-executable exception.
        let _ = build_hook;
        crate::bubblewrap::prepare_invocation(policy, host, command, access)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (policy, host, command, access, build_hook);
        Err(blocked("no supported local backend for plugin isolation"))
    }
}

fn binding_paths(policy: &ValidatedPolicy) -> BTreeSet<&Path> {
    policy
        .read_paths()
        .iter()
        .chain(policy.write_paths())
        .chain(policy.credential_paths())
        .map(PathBuf::as_path)
        .chain(policy.plugin_socket())
        .collect()
}

pub(crate) fn same_binding(current: FileInfo, expected: FileInfo) -> bool {
    current.identity == expected.identity
        && current.kind == expected.kind
        && current.uid == expected.uid
        && current.mode == expected.mode
}

pub(crate) fn require_executable(path: &Path, expected: Identity) -> Result<(), SandboxError> {
    let info = path_info(path)?;
    if info.identity != expected
        || info.kind != FileKind::Regular
        || info.mode & 0o111 == 0
        || info.mode & 0o6000 != 0
    {
        return Err(blocked("plugin executable changed or is unavailable"));
    }
    Ok(())
}

pub(crate) fn path_info(path: &Path) -> Result<FileInfo, SandboxError> {
    let blocked = || blocked("plugin sandbox path is unavailable");
    if !path.is_absolute() {
        return Err(blocked());
    }
    let parent = path.parent().ok_or_else(blocked)?;
    let leaf = path
        .file_name()
        .and_then(|leaf| leaf.to_str())
        .ok_or_else(blocked)?;
    let root = Root::open(parent, true, None).map_err(|_| blocked())?;
    root.stat_at(leaf)
        .map(|stat| stat.info)
        .map_err(|_| blocked())
}

fn inject_environment(
    command: &mut CommandSpec,
    host_env: Vec<(String, String)>,
    bearer: &str,
    allow_api_url: bool,
) -> Result<(), ProcrunError> {
    let invalid = || ProcrunError::InvalidCommand("invalid prepared plugin environment".into());
    let valid_bearer = bearer.strip_prefix("noko_plg_").is_some_and(|value| {
        value.len() == 43
            && value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    });
    if !valid_bearer || host_env.len() > HOST_ENVIRONMENT.len() {
        return Err(invalid());
    }
    let mut names = BTreeSet::new();
    for (key, value) in &host_env {
        if !HOST_ENVIRONMENT.contains(&key.as_str())
            || (!allow_api_url && key == "NOKO_API_URL")
            || !names.insert(key)
            || value.contains('\0')
            || command.env.iter().any(|(existing, _)| existing == key)
        {
            return Err(invalid());
        }
    }
    command.env.extend(host_env);
    command.env.push((TOKEN.into(), bearer.to_owned()));
    Ok(())
}

fn blocked(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}

#[cfg(test)]
mod tests;
