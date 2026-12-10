//! CLI launches that do not receive host IPC capabilities.

use std::{path::PathBuf, time::Duration};

use noko_procrun::{OutputCallback, ProcrunError, RunResult, SystemProcessRunner};
use noko_sandbox::{
    HostPaths, NetworkPolicy, PreparedPluginCommandLaunch, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy,
};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::{
    AuthorizedAction, Entry, MAX_ACTION_STDIN_BYTES, PluginLaunchError, PluginLauncher,
    build_command, environment::command_environment, require_auto_action_sandbox, supervise,
};
use crate::{
    invocation::InvocationEntry,
    manifest::{CommandCwdAccess, CommandStdin, SandboxMode},
    resolution::{PluginResolver, ResolvedCommand, ResolvedWorkflowAction},
};

/// A caller-authorized working directory mount.
#[derive(Debug, Clone)]
pub struct CommandCwdGrant {
    pub path: PathBuf,
    pub writable: bool,
}

/// Arguments and streaming options for a CLI launch.
pub struct CommandLaunchOptions<'a> {
    pub arguments: &'a [String],
    pub timeout: Duration,
    pub stdin: Vec<u8>,
    /// An incrementally consumed source, used only by commands declaring stream mode.
    pub stdin_stream: Option<Box<dyn tokio::io::AsyncRead + Unpin + Send>>,
    pub output: Option<OutputCallback>,
    pub cwd: Option<CommandCwdGrant>,
}

/// The confined command's exit status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CommandExit {
    pub exit_code: i32,
    pub signaled: bool,
}

impl PluginLauncher<'_> {
    /// Execute a resolved command without plugin host IPC.
    pub async fn run_cli_command(
        &self,
        command: &ResolvedCommand,
        options: CommandLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<CommandExit, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        command
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if !command.command().host_scopes.is_empty() {
            return Err(PluginLaunchError::HostScopesRequireIpc);
        }
        if options.stdin.len() > MAX_ACTION_STDIN_BYTES
            || (options.stdin_stream.is_some() && !options.stdin.is_empty())
            || (options.stdin_stream.is_some()
                && command.command().stdin != Some(CommandStdin::Stream))
            || command.command().stdin == Some(CommandStdin::Tty)
        {
            return Err(PluginLaunchError::InvalidInput);
        }
        if options.cwd.as_ref().is_some_and(|cwd| cwd.writable)
            && command.command().cwd_access != Some(CommandCwdAccess::Write)
        {
            return Err(PluginLaunchError::GrantDenied);
        }
        let entry = Entry {
            registration: InvocationEntry::for_resolved_command(command),
            executable: command.pinned_executable().to_owned(),
            identity: command.executable_identity(),
            fixed_args: command.command().args.clone(),
            mode: SandboxMode::Auto,
            timeout_seconds: Some(command.command().effective_timeout_seconds()),
            root: command.plugin_root().to_owned(),
            storage: command.storage_paths().clone(),
            event: None,
            build_runtime: None,
            build_digest: None,
        };
        self.launch_cli(entry, options, cancel, || {
            command
                .require_current()
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let current = PluginResolver::new(self.stores, self.admission)
                .resolve_command(&command.command().name)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            if current.plugin_id() != command.plugin_id()
                || current.command() != command.command()
                || current.pinned_executable() != command.pinned_executable()
                || current.executable_identity() != command.executable_identity()
                || current.plugin_root() != command.plugin_root()
                || current.storage_paths() != command.storage_paths()
            {
                return Err(PluginLaunchError::EntryUnavailable);
            }
            self.check_pinned_digest(
                command.plugin_id(),
                command.pinned_executable(),
                command
                    .executable_digest()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            )
        })
        .await
    }

    /// Execute the exact authorized action without plugin host IPC.
    pub async fn run_cli_action(
        &self,
        authorized: &AuthorizedAction<'_>,
        options: CommandLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<CommandExit, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        authorized
            .resolved
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if !authorized.resolved.declared_host_scopes().is_empty() {
            return Err(PluginLaunchError::HostScopesRequireIpc);
        }
        if options.stdin.len() > MAX_ACTION_STDIN_BYTES || options.stdin_stream.is_some() {
            return Err(PluginLaunchError::InvalidInput);
        }
        if options.cwd.as_ref().is_some_and(|cwd| cwd.writable) {
            return Err(PluginLaunchError::GrantDenied);
        }
        let resolver = PluginResolver::new(self.stores, self.admission);
        let Ok(ResolvedWorkflowAction::External(action)) =
            resolver.resolve_manifest_action(authorized.workflow)
        else {
            return Err(PluginLaunchError::EntryUnavailable);
        };
        self.check_authorized(&action, authorized)?;
        if !action.declared_host_scopes().is_empty() {
            return Err(PluginLaunchError::HostScopesRequireIpc);
        }
        require_auto_action_sandbox(action.sandbox_mode())?;
        let entry = Entry {
            registration: InvocationEntry::for_resolved_action(&action),
            executable: action.pinned_executable().to_owned(),
            identity: action.executable_identity(),
            fixed_args: action.fixed_args().to_vec(),
            mode: SandboxMode::Auto,
            timeout_seconds: Some(action.effective_timeout_seconds()),
            root: action.plugin_root().to_owned(),
            storage: action.storage_paths().clone(),
            event: None,
            build_runtime: None,
            build_digest: None,
        };
        self.launch_cli(entry, options, cancel, || {
            action
                .require_current()
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let Ok(ResolvedWorkflowAction::External(current)) =
                resolver.resolve_manifest_action(action.workflow_id())
            else {
                return Err(PluginLaunchError::EntryUnavailable);
            };
            if action.pinned_executable() != current.pinned_executable()
                || action.executable_identity() != current.executable_identity()
                || action.storage_paths() != current.storage_paths()
                || action.plugin_id() != current.plugin_id()
                || action.action_name() != current.action_name()
                || action.fixed_args() != current.fixed_args()
                || action.declared_host_scopes() != current.declared_host_scopes()
                || action.sandbox_mode() != current.sandbox_mode()
                || action.timeout_seconds() != current.timeout_seconds()
            {
                return Err(PluginLaunchError::EntryUnavailable);
            }
            self.check_authorized(&current, authorized)?;
            self.check_pinned_digest(
                action.plugin_id(),
                action.pinned_executable(),
                action
                    .executable_digest()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            )
        })
        .await
    }

    async fn launch_cli(
        &self,
        entry: Entry,
        options: CommandLaunchOptions<'_>,
        cancel: CancellationToken,
        revalidate: impl FnOnce() -> Result<(), PluginLaunchError>,
    ) -> Result<CommandExit, PluginLaunchError> {
        let timeout = entry.timeout_seconds.map_or(options.timeout, |seconds| {
            options.timeout.min(Duration::from_secs(seconds))
        });
        let deadline = Instant::now()
            .checked_add(timeout)
            .ok_or(PluginLaunchError::InvalidInput)?;
        let mut command = build_command(&entry, options.arguments)?;
        command.output_limit = None;
        command.stdout_limit = Some(0);
        command.stderr_limit = Some(0);
        if let Some(stream) = options.stdin_stream {
            command.stdin_stream = Some(stream);
        } else {
            command.stdin = Some(options.stdin);
        }
        let variables = command_environment(&entry)?;
        let host = HostPaths {
            app_root: self.host.app_root.clone(),
            owner_home: self.host.owner_home.clone(),
            state_dir: entry.storage.state.clone(),
        };
        let mut policy = SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: entry.root.clone(),
            read_paths: vec![entry.executable.clone()],
            write_paths: vec![entry.storage.config.clone(), entry.storage.state.clone()],
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: [(
                "PATH".to_owned(),
                "/usr/bin:/bin:/usr/sbin:/sbin".to_owned(),
            )]
            .into_iter()
            .collect(),
        };
        if let Some(cwd) = &options.cwd {
            policy.read_paths.push(cwd.path.clone());
            if cwd.writable {
                policy.write_paths.push(cwd.path.clone());
            }
        }
        let cwd = options.cwd.map(|grant| grant.path);
        let cancel = cancel.child_token();
        let _cancel_on_drop = cancel.clone().drop_guard();
        supervise::check_time(&cancel, deadline)?;
        let mut preparation = tokio::spawn({
            let cancel = cancel.clone();
            let identity = entry.identity;
            async move {
                PreparedPluginCommandLaunch::prepare_with_cwd(
                    &policy,
                    &host,
                    command,
                    identity,
                    &SystemProcessRunner,
                    cancel,
                    cwd.as_deref(),
                )
                .await
            }
        });
        let prepared = tokio::select! {
            biased;
            _ = cancel.cancelled() => { let _ = preparation.await; return Err(PluginLaunchError::Cancelled); }
            _ = tokio::time::sleep_until(deadline) => { cancel.cancel(); let _ = preparation.await; return Err(PluginLaunchError::Timeout); }
            result = &mut preparation => result.map_err(|_| PluginLaunchError::sandbox_blocked("preparation task failed"))?.map_err(PluginLaunchError::SandboxPreparation)?,
        };
        #[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
        if let Some(hook) = self.after_prepare {
            hook();
        }
        revalidate()?;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            let mut matched = false;
            for store in self.stores {
                let snapshot = store
                    .read()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?;
                if let Some(expected) = snapshot
                    .get(entry.registration.plugin_id())
                    .and_then(|record| record.binary_digest(&entry.executable))
                {
                    if Some(*expected.as_bytes()) != prepared.executable_digest() {
                        return Err(PluginLaunchError::EntryUnavailable);
                    }
                    matched = true;
                }
            }
            if !matched {
                return Err(PluginLaunchError::EntryUnavailable);
            }
        }
        self.notify_migrated(entry.registration.plugin_id())?;
        let _permit = (self.authorizer)(&entry.executable)?;
        supervise::check_time(&cancel, deadline)?;
        let child = prepared.run_with_command_environment(
            variables,
            options.output,
            &SystemProcessRunner,
            cancel.clone(),
        );
        tokio::pin!(child);
        tokio::select! {
            biased;
            _ = cancel.cancelled() => { cleanup(child.await)?; Err(PluginLaunchError::Cancelled) }
            _ = tokio::time::sleep_until(deadline) => { cancel.cancel(); cleanup(child.await)?; Err(PluginLaunchError::Timeout) }
            result = &mut child => result.map(|result| CommandExit { exit_code: result.exit_code, signaled: result.signaled }).map_err(map_error),
        }
    }
}

fn map_error(error: ProcrunError) -> PluginLaunchError {
    match error {
        ProcrunError::Timeout => PluginLaunchError::Timeout,
        ProcrunError::Cancelled => PluginLaunchError::Cancelled,
        ProcrunError::Cleanup(_) | ProcrunError::OwnershipLost => PluginLaunchError::CleanupFailed,
        ProcrunError::InvalidCommand(_) | ProcrunError::Launch(_) => {
            PluginLaunchError::sandbox_blocked("sandbox process launch failed")
        }
        _ => PluginLaunchError::ProcessFailed,
    }
}

fn cleanup(result: Result<RunResult, ProcrunError>) -> Result<(), PluginLaunchError> {
    match result {
        Ok(_) | Err(ProcrunError::Cancelled | ProcrunError::Timeout | ProcrunError::Launch(_)) => {
            Ok(())
        }
        Err(_) => Err(PluginLaunchError::CleanupFailed),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_error_reports_static_reason_without_path() {
        let error = map_error(ProcrunError::InvalidCommand("/private/example".into()));
        let message = error.to_string();
        assert!(message.contains("sandbox policy blocked: sandbox process launch failed"));
        assert!(!message.contains("/private/example"));
    }
}
