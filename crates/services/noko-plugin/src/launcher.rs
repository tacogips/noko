//! Confined subprocess handoff for admitted plugin entries.

mod action;
#[cfg(all(test, unix))]
mod authorized_scope_tests;
#[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
mod authorized_tests;
mod command;
mod environment;
mod event_host;
mod event_stream;
mod stream;
mod supervise;

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::Duration,
};

use noko_fsafe::Identity;
use noko_procrun::{CommandSpec, SystemProcessRunner, TerminationProfile};
use noko_sandbox::{
    NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    prepare_plugin_launch,
};
use noko_session::SessionId;
use thiserror::Error;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::{
    invocation::{
        InvocationEntry, InvocationRegistration, ManifestEntry, PluginInvocationRegistry, ScopeSet,
    },
    lifecycle::{
        BuildHookFailure, ConfinedBuildRunner, PluginAdmission, PluginLifecycle, StagedPluginBuild,
    },
    manifest::{PluginId, SandboxMode},
    registry::{PluginStoragePaths, PluginStore},
    resolution::{PluginResolver, ResolvedAction, ResolvedWorkflowAction},
};

pub use command::{CommandCwdGrant, CommandExit, CommandLaunchOptions};
pub use event_host::{EventLaunchAuthorizer, EventPluginHost, EventStreamRequest};
pub use event_stream::{EventGrantRequest, EventStreamOptions, StreamEnd, StreamExit};
pub use stream::{JsonlLineSink, JsonlStreamOptions};

use environment::{BuildRuntime, ChildEnvironment, build_environment};

const MAX_ARGUMENTS: usize = 256;
const MAX_ARGUMENT_BYTES: usize = 64 * 1024;
const MAX_OUTPUT_BYTES: u64 = 1024 * 1024;

/// Maximum number of bytes accepted as stdin for a plugin action.
/// Individual actions may enforce a lower input limit.
pub const MAX_ACTION_STDIN_BYTES: usize = 8 * 1024 * 1024;

/// Trusted launch configuration supplied by the host composition root.
pub struct PluginLaunchHost {
    pub app_root: PathBuf,
    pub owner_home: PathBuf,
    pub worker_executable: PathBuf,
    pub api_url: Option<Url>,
    /// Private parent for isolated build HOME and temporary state.
    pub build_runtime_parent: Option<PathBuf>,
    /// Bare build tool names to approved, absolute program paths.
    pub build_tools: BTreeMap<String, PathBuf>,
}

/// Workflow mounts provided by the host, independently of plugin variables.
#[derive(Default)]
pub struct PluginWorkflowPaths {
    pub working_dir: Option<PathBuf>,
    pub artifact_dir: Option<PathBuf>,
    pub allowed_read_roots: Vec<PathBuf>,
}

/// Trusted deadline and scope ceiling plus caller arguments. No raw environment is accepted.
pub struct PluginLaunchOptions<'a> {
    pub arguments: &'a [String],
    pub timeout: Duration,
    pub workflow_session_id: Option<SessionId>,
    pub caller_ceiling: ScopeSet,
    pub workflow_paths: PluginWorkflowPaths,
    pub network: NetworkPolicy,
}

impl PluginLaunchOptions<'_> {
    /// Invoke with no optional mounts, scopes, arguments or network access.
    pub fn isolated(timeout: Duration) -> Self {
        Self {
            arguments: &[],
            timeout,
            workflow_session_id: None,
            caller_ceiling: ScopeSet::default(),
            workflow_paths: PluginWorkflowPaths::default(),
            network: NetworkPolicy::Denied,
        }
    }
}

/// Bounded output after credential scrubbing.
#[derive(Debug)]
pub struct PluginProcessOutput {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
    pub signaled: bool,
    pub truncated: bool,
}

/// Launch failures carry no command text, child output, path, or bearer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum PluginLaunchError {
    #[error("plugin entry is unavailable or changed")]
    EntryUnavailable,
    #[error(
        "plugin registry lock timed out while an installed transaction was active; the installed build may be waiting on registry access"
    )]
    RegistryLockTimeout,
    #[error("plugin command requires a plugin host API that plugin exec does not provide")]
    HostScopesRequireIpc,
    #[error("plugin action requests an unsupported sandbox mode")]
    UnsupportedActionSandbox,
    #[error("plugin hook grant does not permit the requested access")]
    GrantDenied,
    #[error("plugin launch inputs exceed policy")]
    InvalidInput,
    #[error("plugin sandbox could not be prepared")]
    SandboxUnavailable,
    #[error("plugin sandbox could not be prepared: {0}")]
    SandboxPreparation(noko_sandbox::SandboxError),
    #[error("plugin authentication could not be issued")]
    CredentialUnavailable,
    #[error("plugin invocation was cancelled")]
    Cancelled,
    #[error("plugin invocation timed out")]
    Timeout,
    #[error("confined plugin process failed")]
    ProcessFailed,
    #[error("plugin runtime cleanup could not be confirmed")]
    CleanupFailed,
}

/// Exact manifest identity and executable selected by a trusted workflow host.
pub struct AuthorizedAction<'a> {
    pub workflow: &'a str,
    pub plugin: &'a PluginId,
    pub action: &'a str,
    pub version: &'a str,
    pub manifest_digest: &'a str,
    pub executable: &'a Path,
    pub resolved: &'a ResolvedAction,
}

/// Host launcher for canonical actions and named manifest hooks.
pub struct PluginLauncher<'a> {
    registry: &'a PluginInvocationRegistry,
    stores: &'a [&'a PluginStore],
    admission: &'a PluginAdmission,
    host: &'a PluginLaunchHost,
    authorizer: &'a LaunchAuthorizer<'a>,
    #[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
    after_prepare: Option<&'a (dyn Fn() + Send + Sync)>,
}

/// Host admission callback. Its returned permit remains alive for the supervised launch.
pub type LaunchAuthorizer<'a> =
    dyn Fn(&Path) -> Result<Box<dyn Send>, PluginLaunchError> + Send + Sync + 'a;

#[derive(Clone, Copy)]
enum Hook<'a> {
    Event(&'a str, &'a serde_json::Value),
    Startup(&'a str),
}

struct Entry {
    registration: InvocationEntry,
    executable: PathBuf,
    identity: Identity,
    fixed_args: Vec<String>,
    mode: SandboxMode,
    timeout_seconds: Option<u64>,
    root: PathBuf,
    storage: PluginStoragePaths,
    event: Option<String>,
    build_runtime: Option<BuildRuntime>,
    build_digest: Option<crate::registry::ManifestDigest>,
}

struct PreparedEntry {
    prepared: noko_sandbox::PreparedPluginLaunch,
    #[cfg(target_os = "macos")]
    staged: noko_sandbox::StagedExecutable,
    variables: Vec<(String, String)>,
    deadline: Instant,
    cancel: CancellationToken,
    registration: InvocationRegistration,
}

impl<'a> PluginLauncher<'a> {
    pub fn new(
        registry: &'a PluginInvocationRegistry,
        stores: &'a [&'a PluginStore],
        admission: &'a PluginAdmission,
        host: &'a PluginLaunchHost,
        authorizer: &'a LaunchAuthorizer<'a>,
    ) -> Self {
        Self {
            registry,
            stores,
            admission,
            host,
            authorizer,
            #[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
            after_prepare: None,
        }
    }

    fn notify_migrated(&self, plugin: &crate::manifest::PluginId) -> Result<(), PluginLaunchError> {
        for store in self.stores {
            let noticed = store
                .update(|snapshot| {
                    let Some(record) = snapshot.get_mut(plugin) else {
                        return Ok(false);
                    };
                    if !record.trust_tier_migrated() {
                        return Ok(false);
                    }
                    record.clear_trust_tier_migrated();
                    Ok(true)
                })
                .map_err(map_registry_launch_error)?;
            if noticed {
                eprintln!(
                    "plugin {plugin} trust was migrated from its declared scopes; review with `noko plugin trust {plugin}`"
                );
            }
        }
        Ok(())
    }

    fn check_pinned_digest(
        &self,
        plugin: &crate::manifest::PluginId,
        path: &std::path::Path,
        digest: crate::registry::ManifestDigest,
    ) -> Result<(), PluginLaunchError> {
        let mut found = false;
        for store in self.stores {
            let snapshot = store.read().map_err(map_registry_launch_error)?;
            if let Some(record) = snapshot.get(plugin)
                && let Some(expected) = record.binary_digest(path)
            {
                if expected != digest {
                    return Err(PluginLaunchError::EntryUnavailable);
                }
                found = true;
            }
        }
        if found {
            Ok(())
        } else {
            Err(PluginLaunchError::EntryUnavailable)
        }
    }

    /// Run a previously authorized command under mandatory confinement. The caller
    /// must check policy against the fixed argument prefix and all trailing arguments.
    pub async fn run_command(
        &self,
        command: &crate::resolution::ResolvedCommand,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        command
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        let entry = Entry {
            registration: InvocationEntry::for_resolved_command(command),
            executable: command.pinned_executable().to_owned(),
            identity: command.executable_identity(),
            fixed_args: command.command().args.clone(),
            mode: SandboxMode::Auto,
            timeout_seconds: command.command().timeout_seconds,
            root: command.plugin_root().to_owned(),
            storage: command.storage_paths().clone(),
            event: None,
            build_runtime: None,
            build_digest: None,
        };
        self.launch(entry, options, None, Instant::now(), cancel, || {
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

    /// Re-resolve the canonical workflow action at handoff without rebinding its executable.
    pub async fn run_action(
        &self,
        workflow: &str,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_action_matching(workflow, None, None, options, None, cancel)
            .await
    }

    /// Run an action with bounded bytes delivered on stdin, followed by EOF.
    pub async fn run_action_with_stdin(
        &self,
        workflow: &str,
        options: PluginLaunchOptions<'_>,
        stdin: &[u8],
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_action_matching(workflow, None, None, options, Some(stdin), cancel)
            .await
    }

    /// Run only when the resolved workflow belongs to the expected plugin and action.
    pub async fn run_action_for(
        &self,
        workflow: &str,
        plugin: &PluginId,
        action: &str,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_action_matching(
            workflow,
            Some((plugin, action)),
            None,
            options,
            None,
            cancel,
        )
        .await
    }

    /// Launch only the exact authorized manifest identity and executable.
    pub async fn run_authorized_action(
        &self,
        authorized: &AuthorizedAction<'_>,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_action_matching(
            authorized.workflow,
            Some((authorized.plugin, authorized.action)),
            Some(authorized),
            options,
            None,
            cancel,
        )
        .await
    }

    /// Launch the exact authorized action with bounded stdin bytes.
    pub async fn run_authorized_action_with_stdin(
        &self,
        authorized: &AuthorizedAction<'_>,
        options: PluginLaunchOptions<'_>,
        stdin: &[u8],
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_action_matching(
            authorized.workflow,
            Some((authorized.plugin, authorized.action)),
            Some(authorized),
            options,
            Some(stdin),
            cancel,
        )
        .await
    }

    /// Launch one named event hook with its compact host event payload.
    pub async fn run_event(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        name: &str,
        event: &serde_json::Value,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_hook(
            store,
            plugin,
            Hook::Event(name, event),
            None,
            options,
            cancel,
        )
        .await
    }

    /// Launch an event hook only if its admitted manifest matches the subscription decision.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_event_for_digest(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        name: &str,
        event: &serde_json::Value,
        digest: crate::registry::ManifestDigest,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_hook(
            store,
            plugin,
            Hook::Event(name, event),
            Some(digest),
            options,
            cancel,
        )
        .await
    }

    /// Supervise one named startup process until completion, cancellation or deadline.
    pub async fn run_startup(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        name: &str,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        self.run_hook(store, plugin, Hook::Startup(name), None, options, cancel)
            .await
    }

    async fn run_hook(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        hook: Hook<'_>,
        expected_digest: Option<crate::registry::ManifestDigest>,
        options: PluginLaunchOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        let started = Instant::now();
        if !self
            .stores
            .iter()
            .any(|registered| std::ptr::eq(*registered, store))
        {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let lifecycle = PluginLifecycle::new(store, self.admission);
        let admitted = lifecycle
            .admit_enabled(plugin)
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if expected_digest.is_some_and(|digest| digest != admitted.manifest_digest()) {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let manifest = admitted.manifest();
        let (selection, pin, arguments, timeout_seconds, event) = match hook {
            Hook::Event(name, payload) => {
                let event = manifest
                    .events()
                    .iter()
                    .find(|event| event.name == name)
                    .ok_or(PluginLaunchError::EntryUnavailable)?;
                if event.mode != crate::manifest::EventMode::Oneshot {
                    return Err(PluginLaunchError::EntryUnavailable);
                }
                if options.network == NetworkPolicy::EgressAllowed
                    && event.network != crate::manifest::NetworkGrant::Egress
                {
                    return Err(PluginLaunchError::GrantDenied);
                }
                (
                    ManifestEntry::Event(name),
                    admitted.event(name),
                    &event.args,
                    event.timeout_seconds,
                    Some(environment::event_payload(payload)?),
                )
            }
            Hook::Startup(name) => {
                let startup = manifest
                    .startup()
                    .iter()
                    .find(|startup| startup.name == name)
                    .ok_or(PluginLaunchError::EntryUnavailable)?;
                (
                    ManifestEntry::Startup(name),
                    admitted.startup(name),
                    &startup.args,
                    None,
                    None,
                )
            }
        };
        let pin = pin.ok_or(PluginLaunchError::EntryUnavailable)?;
        let entry = Entry {
            registration: InvocationEntry::for_manifest(manifest, selection)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            executable: pin.path().to_owned(),
            identity: pin.identity(),
            fixed_args: arguments.clone(),
            mode: SandboxMode::Auto,
            timeout_seconds,
            root: admitted.root_path().to_owned(),
            storage: store.paths(plugin),
            event,
            build_runtime: None,
            build_digest: None,
        };
        self.launch(entry, options, None, started, cancel, || {
            admitted
                .require_current()
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let current = lifecycle
                .admit_enabled(plugin)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            if current.root_path() != admitted.root_path()
                || current.manifest_digest() != admitted.manifest_digest()
            {
                return Err(PluginLaunchError::EntryUnavailable);
            }
            Ok(())
        })
        .await
    }

    /// Execute only a capability issued for the exact installed staging tree.
    pub async fn run_build(
        &self,
        stage: StagedPluginBuild<'_>,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        let started = Instant::now();
        stage
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        let hook = stage.hook();
        let build_tool;
        let (executable, identity, digest) = if hook.command.as_str().contains('/') {
            build_tool = stage
                .pin_build_file(&hook.command)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            (
                build_tool.path().to_owned(),
                build_tool.identity(),
                build_tool
                    .binary_digest()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            )
        } else {
            let tool = self
                .host
                .build_tools
                .get(hook.command.as_str())
                .ok_or(PluginLaunchError::EntryUnavailable)?;
            let identity = environment::approved_program(tool)?;
            let bytes = std::fs::read(tool).map_err(|_| PluginLaunchError::EntryUnavailable)?;
            if environment::approved_program(tool)? != identity {
                return Err(PluginLaunchError::EntryUnavailable);
            }
            (
                tool.clone(),
                identity,
                crate::registry::ManifestDigest::of(&bytes),
            )
        };
        let private = environment::prepare_build_runtime(self.host)?;
        let entry = Entry {
            registration: InvocationEntry::for_manifest(
                stage.manifest(),
                ManifestEntry::Build(stage.index()),
            )
            .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            executable,
            identity,
            fixed_args: hook.args.clone(),
            mode: SandboxMode::Auto,
            timeout_seconds: hook.timeout_seconds,
            root: stage.path().to_owned(),
            storage: private.1,
            event: None,
            build_runtime: Some(private.0),
            build_digest: Some(digest),
        };
        self.launch(
            entry,
            PluginLaunchOptions::isolated(timeout),
            None,
            started,
            cancel,
            || {
                stage
                    .require_current()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)
            },
        )
        .await
    }

    async fn launch(
        &self,
        entry: Entry,
        options: PluginLaunchOptions<'_>,
        stdin: Option<&[u8]>,
        started: Instant,
        cancel: CancellationToken,
        revalidate: impl FnOnce() -> Result<(), PluginLaunchError>,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        let cancel = cancel.child_token();
        let _cancel_on_drop = cancel.clone().drop_guard();
        let prepared_entry = self
            .prepare_entry_launch(&entry, options, stdin, started, cancel, revalidate)
            .await?;
        let PreparedEntry {
            prepared,
            #[cfg(target_os = "macos")]
            staged,
            variables,
            deadline,
            cancel,
            registration,
        } = prepared_entry;
        let permit = (self.authorizer)(&entry.executable)?;
        let lease = self
            .registry
            .issue(registration, Instant::now().into_std())
            .map_err(|_| PluginLaunchError::CredentialUnavailable)?;
        let registry = self.registry.clone();
        tokio::spawn(async move {
            let _permit = permit;
            #[cfg(target_os = "macos")]
            let _staged = staged;
            supervise::run(
                registry,
                lease,
                prepared,
                variables,
                cancel,
                deadline,
                entry.build_runtime,
            )
            .await
        })
        .await
        .map_err(|_| PluginLaunchError::ProcessFailed)?
    }

    async fn prepare_entry_launch(
        &self,
        entry: &Entry,
        options: PluginLaunchOptions<'_>,
        stdin: Option<&[u8]>,
        started: Instant,
        cancel: CancellationToken,
        revalidate: impl FnOnce() -> Result<(), PluginLaunchError>,
    ) -> Result<PreparedEntry, PluginLaunchError> {
        let timeout = entry.timeout_seconds.map_or(options.timeout, |seconds| {
            options.timeout.min(Duration::from_secs(seconds))
        });
        let deadline = started
            .checked_add(timeout)
            .ok_or(PluginLaunchError::InvalidInput)?;
        let mut command = build_command(entry, options.arguments)?;
        command.stdin = stdin.map(<[u8]>::to_vec);
        let ChildEnvironment {
            host,
            variables,
            read_paths,
            write_paths,
        } = build_environment(self.host, entry, &options)?;
        let root_access = if entry.build_runtime.is_some() {
            PluginRootAccess::Writable
        } else {
            PluginRootAccess::ReadOnly
        };
        #[allow(unused_mut)] // The staged executable is added on macOS.
        let mut policy = SandboxPolicy {
            backend: match entry.mode {
                SandboxMode::Auto => SandboxBackend::Auto,
                SandboxMode::Seatbelt => SandboxBackend::Seatbelt,
                SandboxMode::Bubblewrap => SandboxBackend::Bubblewrap,
                SandboxMode::Container => SandboxBackend::Container,
            },
            ipc: SandboxIpcProfile::PluginIpc,
            network: options.network,
            working_dir: entry.root.clone(),
            read_paths,
            write_paths,
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: Default::default(),
        };
        #[cfg(target_os = "macos")]
        let (staged, launch_identity) = {
            use std::os::unix::fs::MetadataExt;
            let staged = noko_sandbox::StagedExecutable::create(
                &entry.executable,
                entry.identity,
                &host.app_root,
            )
            .map_err(PluginLaunchError::SandboxPreparation)?;
            let digest = crate::registry::ManifestDigest::from_bytes(staged.digest());
            if let Some(expected) = entry.build_digest {
                if expected != digest {
                    return Err(PluginLaunchError::EntryUnavailable);
                }
            } else {
                self.check_pinned_digest(
                    entry.registration.plugin_id(),
                    &entry.executable,
                    digest,
                )?;
            }
            let path = staged.path();
            let metadata =
                std::fs::metadata(&path).map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let identity = noko_fsafe::Identity {
                dev: metadata.dev(),
                ino: metadata.ino(),
            };
            staged
                .protect_policy(&mut policy, &host, root_access)
                .map_err(PluginLaunchError::SandboxPreparation)?;
            policy.read_paths.push(path.clone());
            command.path = path;
            (staged, identity)
        };
        #[cfg(not(target_os = "macos"))]
        let launch_identity = entry.identity;
        let cancel = cancel.child_token();
        supervise::check_time(&cancel, deadline)?;
        let mut preparation = tokio::spawn({
            let cancel = cancel.clone();
            let identity = launch_identity;
            async move {
                prepare_plugin_launch(
                    &policy,
                    &host,
                    command,
                    root_access,
                    identity,
                    &SystemProcessRunner,
                    cancel,
                )
                .await
            }
        });
        let prepared = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                let _ = preparation.await;
                return Err(PluginLaunchError::Cancelled);
            }
            _ = tokio::time::sleep_until(deadline) => {
                cancel.cancel();
                let _ = preparation.await;
                return Err(PluginLaunchError::Timeout);
            }
            result = &mut preparation => {
                result.map_err(|_| PluginLaunchError::sandbox_blocked("preparation task failed"))?
                    .map_err(PluginLaunchError::SandboxPreparation)?
            }
        };
        #[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
        if let Some(hook) = self.after_prepare {
            hook();
        }
        revalidate()?;
        if let Some(expected) = entry.build_digest {
            let bytes = std::fs::read(&entry.executable)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            if crate::registry::ManifestDigest::of(&bytes) != expected {
                return Err(PluginLaunchError::EntryUnavailable);
            }
        } else {
            self.notify_migrated(entry.registration.plugin_id())?;
        }
        supervise::check_time(&cancel, deadline)?;
        let registration = InvocationRegistration {
            entry: entry.registration.clone(),
            workflow_session_id: options.workflow_session_id,
            caller_ceiling: options.caller_ceiling,
            confinement_established: true,
            expires_at: deadline.into_std(),
        };
        Ok(PreparedEntry {
            prepared,
            #[cfg(target_os = "macos")]
            staged,
            variables,
            deadline,
            cancel,
            registration,
        })
    }
}

fn map_registry_launch_error(error: crate::registry::RegistryError) -> PluginLaunchError {
    match error {
        crate::registry::RegistryError::LockTimeout => PluginLaunchError::RegistryLockTimeout,
        _ => PluginLaunchError::EntryUnavailable,
    }
}

fn build_command(entry: &Entry, trailing: &[String]) -> Result<CommandSpec, PluginLaunchError> {
    if entry.fixed_args.len().saturating_add(trailing.len()) > MAX_ARGUMENTS {
        return Err(PluginLaunchError::InvalidInput);
    }
    let mut bytes = 0usize;
    for arg in entry.fixed_args.iter().chain(trailing) {
        bytes = bytes.saturating_add(arg.len().saturating_add(1));
        if arg.contains('\0') || bytes > MAX_ARGUMENT_BYTES {
            return Err(PluginLaunchError::InvalidInput);
        }
    }
    let mut command = CommandSpec::new(&entry.executable);
    command.dir = Some(entry.root.clone());
    command.args = entry.fixed_args.iter().chain(trailing).cloned().collect();
    command.inherit_env = false;
    command.termination = TerminationProfile::KillGroupAlways;
    command.output_limit = Some(MAX_OUTPUT_BYTES);
    command.stdout_limit = Some(MAX_OUTPUT_BYTES);
    command.stderr_limit = Some(MAX_OUTPUT_BYTES);
    Ok(command)
}

/// Synchronous installer bridge. Invoke install/update on a blocking thread.
pub struct SupervisedPluginBuildRunner<'a> {
    pub launcher: &'a PluginLauncher<'a>,
    pub runtime: tokio::runtime::Handle,
    pub timeout: Duration,
    pub cancel: CancellationToken,
}

impl ConfinedBuildRunner for SupervisedPluginBuildRunner<'_> {
    fn run_confined(
        &self,
        _path: &Path,
        _hook: &crate::manifest::BuildHook,
    ) -> Result<(), BuildHookFailure> {
        Err(BuildHookFailure::Failed)
    }

    fn run_staged(&self, stage: StagedPluginBuild<'_>) -> Result<(), BuildHookFailure> {
        let result = self
            .runtime
            .block_on(
                self.launcher
                    .run_build(stage, self.timeout, self.cancel.clone()),
            )
            .map_err(|error| match error {
                PluginLaunchError::RegistryLockTimeout => {
                    BuildHookFailure::Registry(crate::registry::RegistryError::LockTimeout)
                }
                _ => BuildHookFailure::Failed,
            })?;
        if result.exit_code != 0 || result.signaled || result.truncated {
            return Err(BuildHookFailure::Failed);
        }
        Ok(())
    }
}

impl PluginLaunchError {
    fn sandbox_blocked(reason: &'static str) -> Self {
        Self::SandboxPreparation(noko_sandbox::SandboxError::PolicyBlocked(reason))
    }
}

fn require_auto_action_sandbox(mode: SandboxMode) -> Result<(), PluginLaunchError> {
    if mode == SandboxMode::Auto {
        Ok(())
    } else {
        Err(PluginLaunchError::UnsupportedActionSandbox)
    }
}

#[cfg(test)]
mod action_policy_tests {
    use super::*;

    #[test]
    fn action_sandbox_must_be_auto() {
        assert_eq!(require_auto_action_sandbox(SandboxMode::Auto), Ok(()));
        for mode in [
            SandboxMode::Seatbelt,
            SandboxMode::Bubblewrap,
            SandboxMode::Container,
        ] {
            assert_eq!(
                require_auto_action_sandbox(mode),
                Err(PluginLaunchError::UnsupportedActionSandbox)
            );
        }
    }

    #[test]
    fn action_timeout_defaults_to_120_seconds() {
        let action: crate::manifest::Action =
            toml::from_str("name = 'run'\nexecutable = 'bin/run'\n").unwrap();
        assert_eq!(action.effective_timeout_seconds(), 120);
        let mut action = action;
        action.timeout_seconds = Some(42);
        assert_eq!(action.effective_timeout_seconds(), 42);
    }
}
