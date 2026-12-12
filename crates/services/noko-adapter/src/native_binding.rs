#![forbid(unsafe_code)]

//! Host-owned D22 binding. Service dispatch must still select the matching node
//! and supply an admitted command, lifecycle and approved inventory for each run.

use std::{path::Path, sync::Arc};

use noko_procrun::CommandSpec;
use noko_sandbox::{
    ContainerInventory, ContainerRegistry, ContainerRuntime, DefaultContainerOverrides,
    GuestSettings, NetworkPolicy, SandboxBackend, WorkflowContainer, container_node_settings,
    validate_sandbox_policy,
};
use noko_workflow::{
    guest_bundle::{GUEST_BUNDLE_ROOT, GuestBundle, bundle_relative},
    instance::sandbox::{Backend, Network, Sandbox},
    model::execution::{decode_command, decode_container},
};
use serde_json::Value;

use crate::{NativeAdapter, NativeHostConfig, stdio_framing::StdioKind};

/// Rejection while binding a native node to host authority.
#[derive(Debug, PartialEq, Eq)]
pub enum NativeBindError {
    /// The selected runtime is not admitted for production execution.
    AppleContainerUnsupported,
    /// The node or host policy failed validation.
    Invalid(String),
    /// A `container` node type also set `sandbox.container`: two selectors name the runtime.
    ConflictingContainerSelectors,
}

impl From<String> for NativeBindError {
    fn from(message: String) -> Self {
        Self::Invalid(message)
    }
}

impl From<&str> for NativeBindError {
    fn from(message: &str) -> Self {
        Self::Invalid(message.to_owned())
    }
}

impl std::fmt::Display for NativeBindError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AppleContainerUnsupported => f.write_str("Apple Container is not admitted"),
            Self::Invalid(message) => f.write_str(message),
            Self::ConflictingContainerSelectors => f.write_str(
                "nodeType 'container' conflicts with sandbox.container: set only one container selector",
            ),
        }
    }
}

impl std::error::Error for NativeBindError {}

/// Bind an effective, previously validated node payload to trusted host inputs.
/// The host supplies a per-node effective policy, including any runtime-owned
/// paths and environment. Its network setting is the maximum permitted by the
/// host. Author-declared paths must already be admitted with the declared access.
/// The effective payload must preserve authored nested network field presence.
/// The host admits literal command and arguments in `config.command`; template
/// expansion and dispatch composition remain the caller's responsibility.
pub fn bind_native_node(
    payload: &Value,
    config: NativeHostConfig,
    overrides: &DefaultContainerOverrides,
    inventory: &ContainerInventory,
) -> Result<NativeAdapter, NativeBindError> {
    bind_native_node_inner(payload, config, overrides, inventory, false)
}

/// Bind a native node with a verified host-owned Apple Container admission.
#[cfg(target_os = "macos")]
pub fn bind_native_node_with_apple_admission(
    payload: &Value,
    config: NativeHostConfig,
    overrides: &DefaultContainerOverrides,
    inventory: &ContainerInventory,
    admission: Arc<noko_sandbox::AppleContainerAdmission>,
) -> Result<NativeAdapter, NativeBindError> {
    bind_native_node_inner(payload, config, overrides, inventory, true)
        .map(|adapter| adapter.with_apple_admission(admission))
}

fn bind_native_node_inner(
    payload: &Value,
    mut config: NativeHostConfig,
    overrides: &DefaultContainerOverrides,
    inventory: &ContainerInventory,
    apple_admitted: bool,
) -> Result<NativeAdapter, NativeBindError> {
    let node = payload
        .as_object()
        .ok_or("node payload must be an object")?;
    if let Some(value) = node.get("timeoutMs") {
        let milliseconds = value
            .as_u64()
            .filter(|value| *value > 0)
            .ok_or("invalid node timeout")?;
        config.timeout = config
            .timeout
            .min(std::time::Duration::from_millis(milliseconds));
    }
    let sandbox_wire = node.get("sandbox");
    let sandbox: Option<Sandbox> = sandbox_wire
        .map(|v| serde_json::from_value(v.clone()).map_err(|_| "invalid sandbox".to_owned()))
        .transpose()?;
    if let Some(s) = &sandbox {
        s.validate().map_err(str::to_owned)?;
        let nested_network = sandbox_wire
            .and_then(|wire| wire.get("container"))
            .and_then(|wire| wire.get("networkPolicy"))
            .and_then(|_| {
                s.container
                    .as_ref()
                    .map(|container| &container.network_policy)
            });
        check_policy(s, nested_network, &mut config)?;
    }
    let kind = node
        .get("nodeType")
        .and_then(Value::as_str)
        .ok_or("node type required")?;
    let registry = || ContainerRegistry::load(&config.host.app_root).map_err(|e| e.to_string());
    let templated;
    let (target, path, args, environment, dir) = match kind {
        "container" => {
            if config.policy.backend != SandboxBackend::Container
                || sandbox
                    .as_ref()
                    .is_some_and(|s| s.backend != Backend::Container)
            {
                return Err("container execution requires container policy".into());
            }
            if node
                .get("container")
                .and_then(Value::as_object)
                .is_some_and(|value| value.contains_key("build"))
            {
                return Err("legacy container builds are unsupported".into());
            }
            let execution = decode_container(
                node.get("container")
                    .cloned()
                    .ok_or("container execution required")?,
            )?;
            let registry = registry()?;
            let target = resolved(
                registry
                    .resolve_workflow_execution(&execution, overrides, inventory)
                    .map_err(|e| e.to_string())?,
                apple_admitted,
            )?;
            if sandbox.as_ref().is_some_and(|s| s.container.is_some()) {
                return Err(NativeBindError::ConflictingContainerSelectors);
            }
            // The authored limits and guest paths; the working directory is
            // inside the image, so it is no host policy path.
            let (limits, guest) = container_node_settings(&execution, config.container_limits)?;
            config.container_limits = limits;
            templated = true;
            let target = target.with_guest(guest);
            let (path, args) = execution
                .command
                .split_first()
                .ok_or("container command required")?;
            (
                Some(target),
                path.clone(),
                args.to_vec(),
                execution.environment,
                None::<String>,
            )
        }
        "command" => {
            let execution = decode_command(
                node.get("command")
                    .cloned()
                    .ok_or("command execution required")?,
            )?;
            if execution.execution_locks.is_some()
                || execution.failure_diagnostics.is_some()
                || execution.cancellation_policy.is_some()
            {
                return Err("command policy requires additional composition".into());
            }
            let target = if let Some(s) = &sandbox {
                if s.backend == Backend::Container {
                    let registry = registry()?;
                    Some(resolved(
                        registry
                            .resolve_workflow_sandbox(s, overrides, inventory)
                            .map_err(|e| e.to_string())?
                            .ok_or("container selection required")?,
                        apple_admitted,
                    )?)
                } else {
                    None
                }
            } else {
                None
            };
            if (config.policy.backend == SandboxBackend::Container) != target.is_some() {
                return Err("container policy and declaration disagree".into());
            }
            // Arguments and environment values of a container command are
            // templates, as in Riela; the executable never is.
            templated = target.is_some();
            let (target, directory) = deliver_bundle(
                payload,
                target,
                &execution.executable,
                execution.working_directory,
            )?;
            (
                target,
                execution.executable,
                execution.arguments,
                execution.environment,
                directory,
            )
        }
        _ => return Err("unsupported native node type".into()),
    };
    if environment
        .iter()
        .any(|(key, value)| config.policy.environment.get(key) != Some(value))
    {
        return Err("node environment was not admitted by host policy".into());
    }
    if dir
        .as_deref()
        .is_some_and(|dir| Path::new(dir) != config.policy.working_dir)
    {
        return Err("working directory conflicts with host policy".into());
    }
    let policy =
        validate_sandbox_policy(&config.policy, &config.host).map_err(|e| e.to_string())?;
    // Include the implicit writable working and state roots and compare the
    // sandbox-admitted physical paths, including system aliases.
    if policy.read_paths().iter().any(|read| {
        policy
            .write_paths()
            .iter()
            .any(|write| read.starts_with(write) || write.starts_with(read))
    }) {
        return Err("sandbox read-only and writable paths overlap".into());
    }
    let mut admitted = (config.command)();
    if admitted.path != Path::new(&path)
        || admitted.args != args
        || admitted
            .dir
            .as_ref()
            .is_some_and(|dir| dir != &config.policy.working_dir)
    {
        return Err("guest command differs from host admission".into());
    }
    // Only arguments and environment values are rendered.
    if templated && admitted.path.as_os_str().to_string_lossy().contains("{{") {
        return Err("the container executable cannot be a template".into());
    }
    // A container guest may name an executable the image resolves, such as
    // `node`; the launcher's own command has an absolute path.
    if kind == "container" && !admitted.path.is_absolute() {
        admitted.path = Path::new("/").join(&admitted.path);
    }
    admitted.validate().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    if !admitted.extra_files.is_empty() {
        return Err("native guest descriptors are owned by the launcher".into());
    }
    if !admitted.env.is_empty()
        || !admitted.unset_env.is_empty()
        || admitted.stdin.is_some()
        || admitted.deadline.is_some()
        || admitted.stdout_limit.is_some()
        || admitted.stderr_limit.is_some()
        || admitted.output_limit.is_some()
        || admitted.on_line.is_some()
        || admitted.on_chunk.is_some()
    {
        return Err("native guest environment, IO and deadline are owned by the launcher".into());
    }
    // Native execution owns the environment, stdio and deadline. Retain the
    // admitted immutable argv and the trusted caller's termination profile.
    let termination = admitted.termination;
    config.command = Arc::new(move || {
        let mut spec = CommandSpec::new(&path);
        spec.args.clone_from(&args);
        spec.inherit_env = false;
        spec.termination = termination;
        spec
    });
    config.container = target;
    let adapter = NativeAdapter::new(config);
    Ok(match (templated, kind) {
        (true, "container") => adapter.with_kind(StdioKind::Container).with_templates(),
        (true, _) => adapter.with_templates(),
        (false, _) => adapter,
    })
}

/// Attach the verified bundle files of a command payload to its container.
/// The returned directory is the remaining host working directory, if any.
fn deliver_bundle(
    payload: &Value,
    target: Option<noko_sandbox::ResolvedContainer>,
    executable: &str,
    directory: Option<String>,
) -> Result<(Option<noko_sandbox::ResolvedContainer>, Option<String>), NativeBindError> {
    let in_bundle = |path: &str| path == GUEST_BUNDLE_ROOT || bundle_relative(path).is_some();
    let bundle = GuestBundle::from_payload(payload).map_err(|error| error.to_string())?;
    let Some(bundle) = bundle else {
        if in_bundle(executable) || directory.as_deref().is_some_and(in_bundle) {
            return Err("the command names bundle files that were not admitted".into());
        }
        return Ok((target, directory));
    };
    let target = target.ok_or("bundle files are delivered only into a container")?;
    if target.runtime() == ContainerRuntime::AppleContainer {
        return Err("bundle files are delivered only through Docker or Podman".into());
    }
    if bundle_relative(executable).is_some_and(|path| bundle.file(path).is_none()) {
        return Err("the command executable is not an admitted bundle file".into());
    }
    let (guest_directory, host_directory) = match directory {
        Some(path) if in_bundle(&path) => (Some(path), None),
        other => (None, other),
    };
    let guest = GuestSettings {
        working_dir: guest_directory,
        bundle: Some(Arc::new(bundle)),
        ..target.guest().clone()
    };
    Ok((Some(target.with_guest(guest)), host_directory))
}

fn resolved(
    decision: WorkflowContainer<'_>,
    apple_admitted: bool,
) -> Result<noko_sandbox::ResolvedContainer, NativeBindError> {
    match decision {
        WorkflowContainer::Resolved(target)
            if target.runtime() == ContainerRuntime::AppleContainer && !apple_admitted =>
        {
            Err(NativeBindError::AppleContainerUnsupported)
        }
        WorkflowContainer::Resolved(target) => Ok(target),
        _ => Err("legacy container declarations are unsupported".into()),
    }
}

fn check_policy(
    s: &Sandbox,
    nested_network: Option<&Network>,
    config: &mut NativeHostConfig,
) -> Result<(), String> {
    let backend = match s.backend {
        Backend::Auto => SandboxBackend::Auto,
        Backend::Container => SandboxBackend::Container,
        Backend::Seatbelt => SandboxBackend::Seatbelt,
        Backend::Bubblewrap => SandboxBackend::Bubblewrap,
    };
    if backend != config.policy.backend {
        return Err("sandbox backend conflicts with host policy".into());
    }
    let network = |n: &Network| match n {
        Network::Denied => NetworkPolicy::Denied,
        Network::EgressAllowed => NetworkPolicy::EgressAllowed,
    };
    let outer_network = network(&s.network_policy);
    if outer_network == NetworkPolicy::EgressAllowed
        && config.policy.network == NetworkPolicy::Denied
        || outer_network == NetworkPolicy::Denied && nested_network == Some(&Network::EgressAllowed)
    {
        return Err("sandbox network conflicts with an enclosing policy".into());
    }
    config.policy.network = nested_network.map_or(outer_network, network);
    let contains = |paths: &[String], approved: &[std::path::PathBuf]| {
        paths
            .iter()
            .all(|p| approved.iter().any(|a| a == Path::new(p)))
    };
    if !contains(&s.read_paths, &config.policy.read_paths)
        || !contains(&s.write_paths, &config.policy.write_paths)
        || !contains(&s.credential_paths, &config.policy.credential_paths)
    {
        return Err("sandbox paths exceed host authority".into());
    }
    if !s.credentials.is_empty()
        || !s.credential_environment.is_empty()
        || s.ephemeral_home
        || s.admission.is_some()
        || !s.environment.is_empty()
        || s.container.as_ref().is_some_and(|c| !c.mounts.is_empty())
    {
        return Err("sandbox declaration requires additional composition".into());
    }
    Ok(())
}
