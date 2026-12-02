//! CLI launches that do not receive host IPC capabilities.

use std::time::Duration;

use noko_procrun::{OutputCallback, ProcrunError, RunResult, SystemProcessRunner};
use noko_sandbox::{
    HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    prepare_plugin_command_launch,
};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::{
    AuthorizedAction, Entry, MAX_ACTION_STDIN_BYTES, PluginLaunchError, PluginLauncher,
    build_command, environment::command_environment, require_auto_action_sandbox, supervise,
};
use crate::{
    invocation::InvocationEntry,
    manifest::SandboxMode,
    resolution::{PluginResolver, ResolvedCommand, ResolvedWorkflowAction},
};

/// Arguments and streaming options for a CLI launch.
pub struct CommandLaunchOptions<'a> {
    pub arguments: &'a [String],
    pub timeout: Duration,
    pub stdin: Vec<u8>,
    pub output: Option<OutputCallback>,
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
        if options.stdin.len() > MAX_ACTION_STDIN_BYTES {
            return Err(PluginLaunchError::InvalidInput);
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
            Ok(())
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
        if options.stdin.len() > MAX_ACTION_STDIN_BYTES {
            return Err(PluginLaunchError::InvalidInput);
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
            self.check_authorized(&current, authorized)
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
        command.stdin = Some(options.stdin);
        let variables = command_environment(&entry)?;
        let host = HostPaths {
            app_root: self.host.app_root.clone(),
            owner_home: self.host.owner_home.clone(),
            state_dir: entry.storage.state.clone(),
        };
        let policy = SandboxPolicy {
            backend: SandboxBackend::Auto,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: entry.root.clone(),
            read_paths: vec![entry.executable.clone()],
            write_paths: vec![entry.storage.config.clone(), entry.storage.state.clone()],
            credential_paths: Vec::new(),
            environment: [(
                "PATH".to_owned(),
                "/usr/bin:/bin:/usr/sbin:/sbin".to_owned(),
            )]
            .into_iter()
            .collect(),
        };
        let cancel = cancel.child_token();
        let _cancel_on_drop = cancel.clone().drop_guard();
        supervise::check_time(&cancel, deadline)?;
        let mut preparation = tokio::spawn({
            let cancel = cancel.clone();
            let identity = entry.identity;
            async move {
                prepare_plugin_command_launch(
                    &policy,
                    &host,
                    command,
                    identity,
                    &SystemProcessRunner,
                    cancel,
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
        #[cfg(all(test, target_os = "macos"))]
        if let Some(hook) = self.after_prepare {
            hook();
        }
        revalidate()?;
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
