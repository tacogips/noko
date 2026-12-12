//! Container inventory and workflow admission.
use crate::composition::Composition;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_sandbox::{
    ContainerInventory, ContainerRegistryStore, ContainerRuntime, DefaultSelection,
};
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;

pub(crate) fn storage_policy(
    ctx: &Composition,
    workspace: &std::path::Path,
) -> Result<noko_sandbox::container_storage::ContainerStoragePolicy, String> {
    let mut policy = noko_sandbox::container_storage::ContainerStoragePolicy::default();
    for (path, private) in [
        (ctx.config_location().path.clone(), true),
        (workspace.join(".noko/config.toml"), false),
    ] {
        let check = noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        };
        let bytes = if private {
            match noko_fsafe::read_private(&path, 1024 * 1024, &check) {
                Ok(bytes) => bytes,
                Err(noko_fsafe::FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    continue;
                }
                Err(error) => {
                    return Err(format!("invalid container storage configuration: {error}"));
                }
            }
        } else {
            match read_project_config(workspace)? {
                Some(bytes) => bytes,
                None => continue,
            }
        };
        let text =
            std::str::from_utf8(&bytes).map_err(|_| "invalid container storage configuration")?;
        let config: toml::Value =
            toml::from_str(text).map_err(|_| "invalid container storage configuration")?;
        if let Some(section) = config.get("container_storage") {
            let section = section
                .as_table()
                .ok_or("invalid container storage configuration")?;
            for (name, slot) in [
                ("minimum_free_mib", &mut policy.minimum_free_mib),
                ("build_cache_budget_mib", &mut policy.build_cache_budget_mib),
            ] {
                if let Some(value) = section.get(name) {
                    let value = value
                        .as_integer()
                        .and_then(|n| u64::try_from(n).ok())
                        .ok_or("invalid container storage configuration")?;
                    *slot = (value != 0).then_some(value);
                }
            }
            if let Some(value) = section.get("command_timeout_seconds") {
                let value = value
                    .as_integer()
                    .and_then(|n| u64::try_from(n).ok())
                    .ok_or("invalid container storage configuration")?;
                policy.command_timeout_seconds = timeout(value)?;
            }
        }
    }
    for (name, slot) in [
        ("NOKO_CONTAINER_MIN_FREE_MIB", &mut policy.minimum_free_mib),
        (
            "NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB",
            &mut policy.build_cache_budget_mib,
        ),
    ] {
        if let Some(value) = ctx.env.get(name) {
            let value: u64 = value.parse().map_err(|_| format!("invalid {name}"))?;
            *slot = (value != 0).then_some(value);
        }
    }
    if let Some(value) = ctx.env.get("NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS") {
        policy.command_timeout_seconds = timeout(
            value
                .parse()
                .map_err(|_| "invalid NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS")?,
        )?;
    }
    Ok(policy)
}

fn read_project_config(workspace: &std::path::Path) -> Result<Option<Vec<u8>>, String> {
    let read = || {
        let root = noko_fsafe::Root::open(workspace, false, None)?;
        let config_dir = root.open_dir(".noko")?;
        config_dir.read_file("config.toml", 1024 * 1024)
    };
    match read() {
        Ok(bytes) => Ok(Some(bytes)),
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok(None)
        }
        Err(error) => Err(format!("invalid container storage configuration: {error}")),
    }
}

fn timeout(value: u64) -> Result<u64, String> {
    match value {
        0 => Ok(120),
        1..=3600 => Ok(value),
        _ => Err("container storage command timeout must be between 1 and 3600 seconds".into()),
    }
}

pub(crate) async fn storage_apple_admission(
    ctx: &Composition,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<Option<std::sync::Arc<noko_sandbox::AppleContainerAdmission>>, String> {
    crate::composition::apple::admission(ctx, runner, cancel)
        .await
        .map_err(|e| e.to_string())
}

/// Check configured free-space limits before dispatching a container operation.
#[allow(dead_code, clippy::too_many_arguments)]
pub(crate) async fn ensure_storage_capacity(
    ctx: &Composition,
    target: &noko_sandbox::ResolvedContainer,
    apple: Option<&noko_sandbox::AppleContainerAdmission>,
    workspace: &std::path::Path,
    policy: &noko_sandbox::container_storage::ContainerStoragePolicy,
    operation: &str,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<(), noko_sandbox::container_storage::InsufficientDiskSpace> {
    use noko_sandbox::container_storage::{
        InsufficientDiskSpace, SystemStorageVolumes, engine_volume, ensure_capacity_for_target,
    };
    if policy.minimum_free_mib.is_none() {
        return Ok(());
    }
    let volume = engine_volume(
        target,
        apple,
        &ctx.home,
        policy.command_timeout_seconds,
        runner,
        cancel.clone(),
    )
    .await
    .map_err(|_| InsufficientDiskSpace {
        operation: operation.to_owned(),
    })?;
    ensure_capacity_for_target(
        target,
        apple,
        workspace,
        &volume,
        policy,
        operation,
        runner,
        &SystemStorageVolumes,
        cancel,
    )
    .await
}

pub(crate) fn parse_runtime(s: &str) -> Result<ContainerRuntime, String> {
    match s {
        "podman" => Ok(ContainerRuntime::Podman),
        "docker" => Ok(ContainerRuntime::Docker),
        "apple-container" => Ok(ContainerRuntime::AppleContainer),
        _ => Err("runtime must be podman, docker, or apple-container".into()),
    }
}
pub(crate) fn runtime_name(rt: ContainerRuntime) -> &'static str {
    match rt {
        ContainerRuntime::Podman => "podman",
        ContainerRuntime::Docker => "docker",
        ContainerRuntime::AppleContainer => "apple-container",
    }
}
pub(crate) async fn inventory(
    ctx: &Composition,
    store: &ContainerRegistryStore,
    name: Option<&String>,
    cancel: CancellationToken,
) -> ContainerInventory {
    inventory_with_runner(ctx, store, name, cancel, &SystemProcessRunner).await
}

/// The host default target: runtime, image and any registered runner path.
fn default_target(
    ctx: &Composition,
    store: &ContainerRegistryStore,
    name: Option<&String>,
) -> Option<(ContainerRuntime, String, Option<PathBuf>)> {
    let profile_target = |name: &str| {
        store
            .show(name)
            .map(|p| (p.runtime, p.image, p.runner_path))
    };
    let stored = || match store.default_view() {
        Some(DefaultSelection::Profile(name)) => profile_target(&name),
        Some(DefaultSelection::Runtime {
            runtime,
            image,
            runner_path,
        }) => Some((runtime, image, runner_path)),
        None => None,
    };
    let overrides = ctx.default_container_overrides().unwrap_or_default();
    if let Some(name) = name {
        profile_target(name)
    } else if let Some(name) = overrides.profile.as_deref() {
        profile_target(name).and_then(|(runtime, image, runner)| {
            if overrides
                .runtime
                .as_deref()
                .is_some_and(|r| parse_runtime(r).ok() != Some(runtime))
            {
                return None;
            }
            Some((runtime, overrides.image.clone().unwrap_or(image), runner))
        })
    } else {
        let existing = stored();
        let runtime = match overrides.runtime.as_deref() {
            Some(value) => parse_runtime(value).ok(),
            None => existing.as_ref().map(|entry| entry.0),
        };
        runtime.and_then(|runtime| {
            let same = existing.filter(|entry| entry.0 == runtime);
            let image = overrides
                .image
                .clone()
                .or_else(|| same.as_ref().map(|entry| entry.1.clone()))?;
            Some((runtime, image, same.and_then(|entry| entry.2)))
        })
    }
}

/// The engine endpoint the operator selected, for builds, probes and runs
/// alike. Docker always has one; Podman only when `CONTAINER_HOST` is set.
///
/// Docker precedence follows its CLI: `DOCKER_HOST`, then `DOCKER_CONTEXT`.
pub(crate) fn engine_endpoint(
    env: &noko_sandbox::EnvMap,
    runtime: ContainerRuntime,
) -> Result<Option<String>, String> {
    let set = |name: &str| env.get(name).filter(|value| !value.is_empty());
    let (variable, default) = match runtime {
        ContainerRuntime::Docker => ("DOCKER_HOST", Some(noko_sandbox::DEFAULT_DOCKER_ENDPOINT)),
        ContainerRuntime::Podman => ("CONTAINER_HOST", None),
        ContainerRuntime::AppleContainer => return Ok(None),
    };
    let (variable, value) = match set(variable) {
        Some(value) => (variable, value.clone()),
        None => match set("DOCKER_CONTEXT")
            .filter(|name| runtime == ContainerRuntime::Docker && name.as_str() != "default")
        {
            Some(name) => ("DOCKER_CONTEXT", docker_context_host(env, name)?),
            None => return Ok(default.map(str::to_owned)),
        },
    };
    ContainerInventory::default()
        .set_endpoint(runtime, &value)
        .map_err(|_| {
            format!(
                "{variable} must name a local socket as unix:///absolute/path; remote engines \
                 are not supported for container nodes"
            )
        })?;
    Ok(Some(value))
}

/// The Docker host stored for a named context, as `docker context` writes it.
fn docker_context_host(env: &noko_sandbox::EnvMap, name: &str) -> Result<String, String> {
    use std::io::Read;
    let unusable = || {
        "DOCKER_CONTEXT does not name a readable local Docker context; set DOCKER_HOST to \
         unix:///absolute/path instead"
            .to_owned()
    };
    let directory = env
        .get("DOCKER_CONFIG")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            env.get("HOME")
                .map(|home| PathBuf::from(home).join(".docker"))
        })
        .filter(|path| path.is_absolute())
        .ok_or_else(unusable)?;
    let digest: String = ring::digest::digest(&ring::digest::SHA256, name.as_bytes())
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let path = directory
        .join("contexts/meta")
        .join(digest)
        .join("meta.json");
    // A regular file only: opening a FIFO here would block composition.
    if !std::fs::metadata(&path).is_ok_and(|info| info.is_file()) {
        return Err(unusable());
    }
    let mut bytes = Vec::new();
    std::fs::File::open(&path)
        .and_then(|file| file.take(64 * 1024).read_to_end(&mut bytes))
        .map_err(|_| unusable())?;
    let metadata: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| unusable())?;
    metadata
        .pointer("/Endpoints/docker/Host")
        .and_then(serde_json::Value::as_str)
        .filter(|_| metadata.get("Name").and_then(serde_json::Value::as_str) == Some(name))
        .map(str::to_owned)
        .ok_or_else(unusable)
}

/// Why this host can never run container nodes on `runtime`, if it cannot.
pub(crate) fn platform_refusal(runtime: ContainerRuntime) -> Option<String> {
    (cfg!(target_os = "macos") && runtime == ContainerRuntime::Podman).then(|| {
        "podman cannot run container nodes on macOS; select apple-container or docker".into()
    })
}

/// The selected engine's endpoint must be usable.
pub(crate) fn check_engine(
    env: &noko_sandbox::EnvMap,
    runtime: ContainerRuntime,
) -> Result<(), String> {
    engine_endpoint(env, runtime)
        .map(|_| ())
        .map_err(|error| platform_refusal(runtime).unwrap_or(error))
}

/// The whole environment of a probe or build client: never the ambient engine
/// selection (`DOCKER_HOST`, `DOCKER_CONTEXT`, `CONTAINER_HOST`).
pub(crate) fn client_environment(env: &noko_sandbox::EnvMap) -> Vec<(String, String)> {
    ["HOME", "PATH", "XDG_RUNTIME_DIR"]
        .iter()
        .filter_map(|key| Some(((*key).to_owned(), env.get(*key)?.clone())))
        .collect()
}

pub(crate) async fn inventory_with_runner(
    ctx: &Composition,
    store: &ContainerRegistryStore,
    name: Option<&String>,
    cancel: CancellationToken,
    probe_runner: &dyn ProcessRunner,
) -> ContainerInventory {
    let mut inventory = ContainerInventory::default();
    // An unusable value is reported when a node selects that runtime.
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
        if let Ok(Some(endpoint)) = engine_endpoint(&ctx.env, runtime) {
            let _ = inventory.set_endpoint(runtime, &endpoint);
        }
    }
    // An unusable engine selection is never probed: nothing is registered, so
    // no command can fall back to another engine.
    if let Some((runtime, image, runner)) = default_target(ctx, store, name)
        && let Ok(endpoint) = engine_endpoint(&ctx.env, runtime)
    {
        // Apple Container launches accept only the admitted CLI, so a missing
        // runner falls back to it and never to a PATH lookup. A configuration
        // error is reported by the admission check or `include_explicit_apple`.
        let runner = runner.or_else(|| {
            if runtime == ContainerRuntime::AppleContainer {
                crate::composition::apple::configured_cli_path(ctx)
                    .ok()
                    .flatten()
            } else {
                find_path(ctx, runtime_name(runtime))
            }
        });
        if let Some(runner) = runner {
            let available = if runtime == ContainerRuntime::AppleContainer {
                true
            } else {
                let mut spec = CommandSpec::new(&runner);
                spec.args = noko_sandbox::engine_arguments(runtime, endpoint.as_deref());
                spec.inherit_env = false;
                spec.env = client_environment(&ctx.env);
                spec.args
                    .extend(["image".into(), "inspect".into(), image.clone()]);
                spec.deadline = std::time::SystemTime::now()
                    .checked_add(std::time::Duration::from_secs(5))
                    .map(Into::into);
                spec.stdout_limit = Some(65536);
                spec.stderr_limit = Some(65536);
                probe_runner
                    .run(spec, cancel)
                    .await
                    .is_ok_and(|result| result.exit_code == 0 && !result.signaled)
            };
            let images = if available { vec![image] } else { Vec::new() };
            let _ = inventory.register(runtime, runner, images);
        }
    }
    inventory
}
pub(super) fn find_path(ctx: &Composition, name: &str) -> Option<PathBuf> {
    ctx.env
        .get("PATH")
        .into_iter()
        .flat_map(|path| std::env::split_paths(path))
        .filter(|p| p.is_absolute())
        .map(|p| p.join(name))
        .find(|p| p.is_file())
}

/// How an operator supplies the runner an Apple Container selection lacks.
pub(crate) const APPLE_RUNNER_HELP: &str = "set runnerPath, or enable [sandbox.apple_container] \
     with cli_path (the Apple `container` CLI) and allowed_versions in ~/.noko/config.toml (mode 0600)";

/// Add inventory for explicit Apple runtime selections. A selection without a
/// runner path uses the host default's runner, then the configured CLI that
/// admission verifies. It fails here when there is neither.
pub(crate) fn include_explicit_apple(
    ctx: &Composition,
    definition: &noko_workflow::model::WorkflowDefinition,
    registry: &noko_sandbox::ContainerRegistry,
    inventory: &mut ContainerInventory,
    _env: &noko_sandbox::EnvMap,
    defaults: &noko_workflow::model::WorkflowDefaults,
) -> Result<(), ContainerPrecheckError> {
    use noko_workflow::instance::sandbox::{ContainerSelection, Runtime};
    use noko_workflow::model::NodeKind;
    let overrides = ctx.default_container_overrides().unwrap_or_default();
    let default = registry
        .resolve(
            &noko_sandbox::ContainerSelection::Default,
            &overrides,
            inventory,
        )
        .ok()
        .filter(|target| target.runtime() == ContainerRuntime::AppleContainer);
    let store = ContainerRegistryStore::open(&ctx.app_root).ok();
    let fallback = || -> Result<Option<PathBuf>, ContainerPrecheckError> {
        match &default {
            Some(target) => Ok(Some(target.runner_path().to_owned())),
            None => crate::composition::apple::configured_cli_path(ctx)
                .map_err(|_| ContainerPrecheckError::AppleNotAdmitted("invalid configuration")),
        }
    };
    let required = |node: &str| {
        fallback()?.ok_or_else(|| ContainerPrecheckError::AppleRunnerMissing {
            reason: if cfg!(target_os = "macos") {
                "not configured"
            } else {
                "unsupported host"
            },
            node: node.to_owned(),
        })
    };
    let host_default_is_apple = default.is_none()
        && store.as_ref().is_some_and(|store| {
            default_target(ctx, store, None).is_some_and(|(runtime, _, runner)| {
                runtime == ContainerRuntime::AppleContainer && runner.is_none()
            })
        });
    let mut entries = std::collections::BTreeMap::<PathBuf, Vec<String>>::new();
    if let Some(target) = &default {
        entries
            .entry(target.runner_path().to_owned())
            .or_default()
            .push(target.image().to_owned());
    }
    let mut add = |node: &str,
                   selection: Option<ContainerSelection<'_>>|
     -> Result<(), ContainerPrecheckError> {
        let (runner, image) = match selection {
            Some(ContainerSelection::Default) => {
                if host_default_is_apple {
                    required(node)?;
                }
                return Ok(());
            }
            Some(ContainerSelection::Runtime {
                runtime: Runtime::AppleContainer,
                image: Some(image),
                runner_path,
            }) => (
                match runner_path {
                    Some(path) => PathBuf::from(path),
                    None => required(node)?,
                },
                image.to_owned(),
            ),
            Some(ContainerSelection::Profile {
                name,
                image,
                runner_path,
            }) => {
                let Some(profile) = store.as_ref().and_then(|store| store.show(name)) else {
                    return Ok(());
                };
                if profile.runtime != ContainerRuntime::AppleContainer {
                    return Ok(());
                }
                (
                    match runner_path.map(PathBuf::from).or(profile.runner_path) {
                        Some(path) => path,
                        None => required(node)?,
                    },
                    image.map(str::to_owned).unwrap_or(profile.image),
                )
            }
            _ => return Ok(()),
        };
        entries.entry(runner).or_default().push(image);
        Ok(())
    };
    for node in definition
        .authored()
        .nodes
        .iter()
        .chain(&definition.authored().node_registry)
    {
        let attributes = match &node.kind {
            NodeKind::Agent(v) => &v.attributes,
            NodeKind::Command(v) => &v.attributes,
            NodeKind::Container(v) => &v.attributes,
            NodeKind::Plugin(v) => &v.attributes,
            NodeKind::Projection(v) => &v.attributes,
            NodeKind::Sleep(v) => &v.attributes,
            NodeKind::Registry(v) => &v.attributes,
        };
        if let Some(sandbox) = attributes.get("sandbox").and_then(|v| {
            serde_json::from_value::<noko_workflow::instance::sandbox::Sandbox>(v.clone()).ok()
        }) {
            add(node.id.as_str(), sandbox.container_selection())?;
        }
        if matches!(node.kind, NodeKind::Container(_))
            && let Some(execution) = attributes
                .get("container")
                .and_then(|v| effective_container(defaults, v).ok())
                .and_then(|v| noko_workflow::model::execution::decode_container(v).ok())
        {
            add(node.id.as_str(), execution.container_selection())?;
        }
    }
    for (runner, images) in entries {
        let _ = inventory.register(ContainerRuntime::AppleContainer, runner, images);
    }
    if let Some(target) = &default {
        let _ =
            inventory.set_preferred_runner(ContainerRuntime::AppleContainer, target.runner_path());
    }
    Ok(())
}

/// The container declaration after `defaults.containerRuntime`. A declaration
/// with `build` is left as authored: provisioning rejects `build` itself.
fn effective_container(
    defaults: &noko_workflow::model::WorkflowDefaults,
    authored: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    if authored.get("build").is_some() {
        return Ok(authored.clone());
    }
    noko_workflow::container_defaults::apply_container_runtime_default(defaults, authored.clone())
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ContainerPrecheckError {
    #[error("container selection or engine is not admitted")]
    NativeNotAdmitted,
    #[error("Apple Container is not admitted on this host: {0}")]
    AppleNotAdmitted(&'static str),
    /// Apple Container is selected and nothing supplies its runner.
    #[error(
        "Apple Container is not admitted on this host: {reason}; node {node} selects Apple \
         Container without a runner path and there is no Apple container runner: {APPLE_RUNNER_HELP}"
    )]
    AppleRunnerMissing { reason: &'static str, node: String },
    #[error(transparent)]
    InsufficientDiskSpace(#[from] noko_sandbox::container_storage::InsufficientDiskSpace),
    #[error("invalid container storage configuration: {0}")]
    StoragePolicy(String),
    #[error("invalid sandbox declaration")]
    InvalidSandbox,
    /// The authored workflow container runtime default cannot be honored.
    #[error("container node {node}: {message}")]
    ContainerRuntime { node: String, message: String },
    #[error(transparent)]
    Unavailable(#[from] noko_sandbox::WorkflowContainerError),
}

#[derive(Debug, Default)]
pub(crate) struct ContainerUse {
    pub apple: bool,
    pub targets: Vec<noko_sandbox::ResolvedContainer>,
}

impl ContainerUse {
    fn add(&mut self, target: noko_sandbox::ResolvedContainer) {
        self.apple |= target.runtime() == ContainerRuntime::AppleContainer;
        if !self.targets.contains(&target) {
            self.targets.push(target);
        }
    }

    pub(crate) fn merge(&mut self, other: Self) {
        for target in other.targets {
            self.add(target);
        }
    }
}

/// Check all resolved container targets before constructing a session.
pub(crate) async fn pre_dispatch_storage(
    ctx: &Composition,
    used: &ContainerUse,
    workspace: &std::path::Path,
    apple: Option<&noko_sandbox::AppleContainerAdmission>,
) -> Result<(), ContainerPrecheckError> {
    if used.targets.is_empty() {
        return Ok(());
    }
    let policy = storage_policy(ctx, workspace).map_err(ContainerPrecheckError::StoragePolicy)?;
    for target in &used.targets {
        ensure_storage_capacity(
            ctx,
            target,
            apple,
            workspace,
            &policy,
            "container operation",
            &SystemProcessRunner,
            CancellationToken::new(),
        )
        .await?;
    }
    Ok(())
}

/// Report an unusable engine selection by name, before the missing inventory
/// it causes turns into a generic resolution failure.
fn selected_engine(
    registry: &noko_sandbox::ContainerRegistry,
    overrides: &noko_sandbox::DefaultContainerOverrides,
    env: &noko_sandbox::EnvMap,
    selection: Option<noko_workflow::instance::sandbox::ContainerSelection<'_>>,
    node: &noko_workflow::model::NodeId,
) -> Result<Option<ContainerRuntime>, ContainerPrecheckError> {
    let runtime = selection.and_then(|selection| registry.workflow_runtime(selection, overrides));
    if let Some(runtime) = runtime
        && let Err(message) = engine_endpoint(env, runtime)
    {
        return Err(ContainerPrecheckError::ContainerRuntime {
            node: node.to_string(),
            message: platform_refusal(runtime).unwrap_or(message),
        });
    }
    Ok(runtime)
}

/// A required default that did not resolve, naming a platform refusal if any.
fn unresolved_default(
    error: noko_sandbox::WorkflowContainerError,
    runtime: Option<ContainerRuntime>,
    node: &noko_workflow::model::NodeId,
) -> ContainerPrecheckError {
    match runtime.and_then(platform_refusal) {
        Some(message) => ContainerPrecheckError::ContainerRuntime {
            node: node.to_string(),
            message,
        },
        None => error.into(),
    }
}

/// Resolve container selections before a session is created.
pub(crate) fn precheck(
    definition: &noko_workflow::model::WorkflowDefinition,
    registry: &noko_sandbox::ContainerRegistry,
    inventory: &ContainerInventory,
    overrides: &noko_sandbox::DefaultContainerOverrides,
    env: &noko_sandbox::EnvMap,
    defaults: &noko_workflow::model::WorkflowDefaults,
) -> Result<ContainerUse, ContainerPrecheckError> {
    use noko_sandbox::WorkflowContainer;
    use noko_workflow::instance::sandbox::ContainerSelection;
    use noko_workflow::model::NodeKind;
    let mut used = ContainerUse::default();
    for node in definition
        .authored()
        .nodes
        .iter()
        .chain(&definition.authored().node_registry)
    {
        let attributes = match &node.kind {
            NodeKind::Agent(v) => &v.attributes,
            NodeKind::Command(v) => &v.attributes,
            NodeKind::Container(v) => &v.attributes,
            NodeKind::Plugin(v) => &v.attributes,
            NodeKind::Projection(v) => &v.attributes,
            NodeKind::Sleep(v) => &v.attributes,
            NodeKind::Registry(v) => &v.attributes,
        };
        if let Some(value) = attributes.get("sandbox") {
            let sandbox: noko_workflow::instance::sandbox::Sandbox =
                serde_json::from_value(value.clone())
                    .map_err(|_| ContainerPrecheckError::InvalidSandbox)?;
            let selection = sandbox.container_selection();
            let runtime = selected_engine(registry, overrides, env, selection, &node.id)?;
            let result = registry.resolve_workflow_sandbox(&sandbox, overrides, inventory);
            if matches!(selection, Some(ContainerSelection::Default)) {
                if let Some(WorkflowContainer::Resolved(target)) =
                    result.map_err(|error| unresolved_default(error, runtime, &node.id))?
                {
                    used.add(target);
                }
            } else if let Ok(Some(WorkflowContainer::Resolved(target))) = result {
                used.add(target);
            }
        }
        if matches!(node.kind, NodeKind::Container(_))
            && let Some(value) = attributes.get("container")
        {
            let effective = effective_container(defaults, value).map_err(|message| {
                ContainerPrecheckError::ContainerRuntime {
                    node: node.id.to_string(),
                    message,
                }
            })?;
            let Ok(execution) = noko_workflow::model::execution::decode_container(effective) else {
                continue;
            };
            let selection = execution.container_selection();
            let runtime = selected_engine(registry, overrides, env, selection, &node.id)?;
            let result = registry.resolve_workflow_execution(&execution, overrides, inventory);
            if matches!(selection, Some(ContainerSelection::Default)) {
                if let WorkflowContainer::Resolved(target) =
                    result.map_err(|error| unresolved_default(error, runtime, &node.id))?
                {
                    used.add(target);
                }
            } else if let Ok(WorkflowContainer::Resolved(target)) = result {
                used.add(target);
            }
        }
    }
    Ok(used)
}

#[cfg(test)]
mod tests;
