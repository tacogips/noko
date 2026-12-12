//! Fail-closed configuration of native container nodes for CLI composition.

mod bundle;

use crate::composition::execution::container::{check_engine, platform_refusal};
use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_clock::Clock;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_redact::Redactor;
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    EnvMap, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
    WorkflowContainer, container_node_settings,
};
use noko_server::builtin_execution::NativeNodeKey;
#[cfg(test)]
use noko_workflow::model::NodeId;
use noko_workflow::{
    container_defaults::apply_container_runtime_default,
    model::{
        NodeKind, WorkflowDefinition,
        execution::{decode_command, decode_container},
    },
    validate::NodePayloads,
};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
    time::Duration,
};

#[derive(Debug, thiserror::Error)]
pub(crate) enum NativeNodeError {
    #[error("container selection or engine is not admitted")]
    ContainerGuard,
    #[error("invalid native node payload")]
    InvalidPayload,
    /// The authored container runtime cannot be honored by this host.
    #[error("{0}")]
    ContainerRuntime(String),
}

/// All fields are trusted host inputs; workflow payloads never confer authority.
pub(crate) struct NativeNodeInputs<'a> {
    pub definition: &'a WorkflowDefinition,
    pub payloads: &'a NodePayloads,
    pub inventory: &'a ContainerInventory,
    pub registry: &'a ContainerRegistry,
    pub default_container: &'a noko_sandbox::DefaultContainerOverrides,
    pub env: &'a EnvMap,
    pub host: &'a HostPaths,
    pub pool: Arc<AdmissionPool>,
    pub clock: Arc<dyn Clock>,
    pub identity: &'a str,
}

pub(crate) fn provision(
    input: NativeNodeInputs<'_>,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    // Production executions each get a leased run-* state directory under the
    // host native-state base (P11-IMPL11-NATIVE; owner markers enable the sweep).
    let lifecycle = Arc::new(NativeLifecycle::default());
    lifecycle.enable_execution_state(input.host.state_dir.clone());
    provision_with_runner(input, Arc::new(SystemProcessRunner), false, lifecycle)
}

#[cfg(test)]
pub(crate) fn provision_test(
    input: NativeNodeInputs<'_>,
    runner: Arc<dyn ProcessRunner>,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    provision_with_runner(input, runner, true, Arc::new(NativeLifecycle::default()))
}

fn provision_with_runner(
    input: NativeNodeInputs<'_>,
    runner: Arc<dyn ProcessRunner>,
    test_admission: bool,
    lifecycle: Arc<NativeLifecycle>,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    let mut result = BTreeMap::new();
    let mut seen = BTreeSet::new();
    for node in input
        .definition
        .authored()
        .nodes
        .iter()
        .chain(&input.definition.authored().node_registry)
    {
        if !seen.insert(node.id.clone()) {
            continue;
        }
        let payload = input.payloads.get(&node.id);
        let kind = payload
            .and_then(|v| v.get("nodeType"))
            .and_then(Value::as_str);
        let sandbox = payload.and_then(|v| v.get("sandbox"));
        let container_command = kind == Some("command")
            && sandbox
                .and_then(|v| v.get("backend"))
                .and_then(Value::as_str)
                == Some("container");
        if !container_selected(&node.kind, payload) {
            continue;
        }
        let payload = payload.ok_or(NativeNodeError::InvalidPayload)?;
        match &node.kind {
            NodeKind::Container(_) if kind == Some("container") => {}
            // D-P11-BUNDLE-CMD: bundle `nodeFile` command nodes are registry nodes.
            NodeKind::Registry(r)
                if r.plugin.is_none() && (kind == Some("container") || container_command) => {}
            NodeKind::Command(_) if container_command => {}
            _ => return Err(NativeNodeError::InvalidPayload),
        }
        let mut applied_default = None;
        let mut limits = ContainerLimits::default();
        let (argv, target, environment, working_directory) = match kind {
            Some("container") => {
                let authored = payload
                    .get("container")
                    .cloned()
                    .ok_or(NativeNodeError::InvalidPayload)?;
                let defaults = &input.definition.authored().defaults;
                if authored.get("build").is_some() {
                    return Err(NativeNodeError::ContainerRuntime(format!(
                        "container node {}: container.build is not supported; \
                         build the image first and reference it with container.image",
                        node.id
                    )));
                }
                let effective = apply_container_runtime_default(defaults, authored.clone())
                    .map_err(|message| {
                        NativeNodeError::ContainerRuntime(format!(
                            "container node {}: {message}",
                            node.id
                        ))
                    })?;
                if effective != authored {
                    applied_default = effective["runtime"].as_str().map(str::to_owned);
                }
                let unusable = || guard(&node.id, applied_default.as_deref());
                let exec = decode_container(effective.clone())
                    .map_err(|_| NativeNodeError::InvalidPayload)?;
                let invalid = |message: String| {
                    NativeNodeError::ContainerRuntime(format!(
                        "container node {}: {message}",
                        node.id
                    ))
                };
                let (requested, guest) =
                    container_node_settings(&exec, limits).map_err(&invalid)?;
                limits = requested;
                // Named before resolution: an unusable engine has no inventory.
                let selected = exec.container_selection().and_then(|selection| {
                    input
                        .registry
                        .workflow_runtime(selection, input.default_container)
                });
                if let Some(runtime) = selected {
                    check_engine(input.env, runtime).map_err(&invalid)?;
                }
                let refused = || {
                    selected
                        .and_then(platform_refusal)
                        .map_or_else(unusable, &invalid)
                };
                if exec
                    .command
                    .first()
                    .is_some_and(|program| program.contains("{{"))
                {
                    return Err(invalid(
                        "the executable (entrypoint or command[0]) cannot be a template".into(),
                    ));
                }
                let resolved = input
                    .registry
                    .resolve_workflow_execution(&exec, input.default_container, input.inventory)
                    .map_err(|_| refused())?;
                let target = match resolved {
                    WorkflowContainer::Resolved(target) => target,
                    _ => return Err(refused()),
                };
                check_engine(input.env, target.runtime()).map_err(&invalid)?;
                let target = target.with_guest(guest);
                (
                    exec.command,
                    target,
                    exec.environment,
                    // Inside the image; carried by the target, not the host.
                    None,
                )
            }
            Some("command") if container_command => {
                let exec = decode_command(
                    payload
                        .get("command")
                        .cloned()
                        .ok_or(NativeNodeError::InvalidPayload)?,
                )
                .map_err(|_| NativeNodeError::InvalidPayload)?;
                if exec.execution_locks.is_some()
                    || exec.failure_diagnostics.is_some()
                    || exec.cancellation_policy.is_some()
                {
                    return Err(NativeNodeError::InvalidPayload);
                }
                let sandbox: noko_workflow::instance::sandbox::Sandbox = serde_json::from_value(
                    sandbox.cloned().ok_or(NativeNodeError::InvalidPayload)?,
                )
                .map_err(|_| NativeNodeError::InvalidPayload)?;
                let invalid = |message: String| command_error(&node.id, &message);
                let selected = sandbox.container_selection().and_then(|selection| {
                    input
                        .registry
                        .workflow_runtime(selection, input.default_container)
                });
                if let Some(runtime) = selected {
                    check_engine(input.env, runtime).map_err(invalid)?;
                }
                let refused = || {
                    selected
                        .and_then(platform_refusal)
                        .map_or(NativeNodeError::ContainerGuard, invalid)
                };
                let target = match input
                    .registry
                    .resolve_workflow_sandbox(&sandbox, input.default_container, input.inventory)
                    .map_err(|_| refused())?
                {
                    Some(WorkflowContainer::Resolved(target)) => target,
                    _ => return Err(refused()),
                };
                check_engine(input.env, target.runtime()).map_err(invalid)?;
                let bundled = bundle::admit(&node.id, payload, &target, &exec)?;
                let working_directory = bundled.host_directory(exec.working_directory);
                let target = bundled.apply(target);
                let mut argv = vec![exec.executable];
                argv.extend(exec.arguments);
                (argv, target, exec.environment, working_directory)
            }
            _ => return Err(NativeNodeError::InvalidPayload),
        };
        if argv.is_empty()
            || argv.len() > 1024
            || argv
                .iter()
                .any(|arg| arg.len() > 32768 || arg.contains('\0'))
            || argv[0].is_empty()
            || argv[0].starts_with('-')
            // Container nodes may name an executable the image resolves.
            || (kind != Some("container") && !std::path::Path::new(&argv[0]).is_absolute())
            || argv.iter().map(String::len).sum::<usize>() > 131072
        {
            return Err(NativeNodeError::InvalidPayload);
        }
        if environment
            .iter()
            .any(|(key, value)| key.is_empty() || key.contains(['=', '\0']) || value.contains('\0'))
            || working_directory
                .as_deref()
                .is_some_and(|p| std::path::Path::new(p) != input.host.state_dir)
        {
            return Err(NativeNodeError::InvalidPayload);
        }
        // Without a host broker, Linux nodes take the route that shares no
        // host path, as Docker does on macOS.
        #[cfg(target_os = "linux")]
        let admitted = matches!(
            target.runtime(),
            ContainerRuntime::Docker | ContainerRuntime::Podman
        );
        #[cfg(target_os = "macos")]
        let admitted = matches!(
            target.runtime(),
            ContainerRuntime::AppleContainer | ContainerRuntime::Docker
        );
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        let admitted = false;
        if !admitted && !(cfg!(test) && test_admission) {
            return Err(match platform_refusal(target.runtime()) {
                Some(message) if kind == Some("container") => NativeNodeError::ContainerRuntime(
                    format!("container node {}: {message}", node.id),
                ),
                Some(message) => command_error(&node.id, &message),
                None => guard(&node.id, applied_default.as_deref()),
            });
        }
        {
            let timeout = match payload.get("timeoutMs") {
                None => Duration::from_secs(300),
                Some(value) => Duration::from_millis(
                    value
                        .as_u64()
                        .filter(|n| *n > 0)
                        .ok_or(NativeNodeError::InvalidPayload)?,
                )
                .min(Duration::from_secs(300)),
            };
            let mut redactor = Redactor::new();
            redactor.register_env_values(input.env.values().cloned());
            let clock = input.clock.clone();
            let identity = input.identity.to_owned();
            let command = Arc::new(move || {
                let mut command = CommandSpec::new(&argv[0]);
                command.args = argv[1..].to_vec();
                command.inherit_env = false;
                command
            });
            result.insert(
                NativeNodeKey {
                    workflow: input.definition.authored().id.clone(),
                    node: node.id.clone(),
                },
                NativeHostConfig {
                    command,
                    policy: SandboxPolicy {
                        backend: SandboxBackend::Container,
                        ipc: SandboxIpcProfile::GeneralCommand,
                        network: NetworkPolicy::Denied,
                        working_dir: input.host.state_dir.clone(),
                        read_paths: vec![],
                        write_paths: vec![],
                        deny_write_paths: Vec::new(),
                        credential_paths: vec![],
                        environment: environment.into_iter().collect(),
                    },
                    host: input.host.clone(),
                    container: Some(target),
                    container_limits: limits,
                    pool: input.pool.clone(),
                    weight: 1,
                    timeout,
                    runner: runner.clone(),
                    redactor,
                    progress_event: Arc::new(move || noko_runner::dispatch::ObservedBackendEvent {
                        kind: "output".into(),
                        is_heartbeat: false,
                        backend_session_id: None,
                        streamed_text_delta: None,
                        payload: serde_json::json!({"backendIdentity": identity}),
                        observed_at: clock.now(),
                    }),
                    lifecycle: lifecycle.clone(),
                },
            );
        }
    }
    Ok(result)
}

fn command_error(node: &noko_workflow::model::NodeId, message: &str) -> NativeNodeError {
    NativeNodeError::ContainerRuntime(format!("command node {node}: {message}"))
}

/// Name the workflow default when it selected an unusable runtime.
fn guard(node: &noko_workflow::model::NodeId, applied_default: Option<&str>) -> NativeNodeError {
    match applied_default {
        None => NativeNodeError::ContainerGuard,
        Some(runtime) => NativeNodeError::ContainerRuntime(format!(
            "container node {node}: defaults.containerRuntime.runnerKind {runtime} cannot be \
             honored on this host; register and admit that engine and image, or change the default"
        )),
    }
}

fn container_sandbox(value: &Value) -> bool {
    value.get("backend").and_then(Value::as_str) == Some("container")
        || value.get("container").is_some()
}

fn container_selected(kind: &NodeKind, payload: Option<&Value>) -> bool {
    authored_container_request(kind)
        || payload
            .and_then(|v| v.get("nodeType"))
            .and_then(Value::as_str)
            == Some("container")
        || payload
            .and_then(|v| v.get("sandbox"))
            .is_some_and(container_sandbox)
        || payload.is_some_and(|v| v.get("container").is_some())
}

pub(crate) fn has_container_nodes(
    definition: &WorkflowDefinition,
    payloads: &NodePayloads,
) -> bool {
    definition
        .authored()
        .nodes
        .iter()
        .chain(&definition.authored().node_registry)
        .any(|node| container_selected(&node.kind, payloads.get(&node.id)))
}

fn authored_container_request(kind: &NodeKind) -> bool {
    let attributes = match kind {
        NodeKind::Container(_) => return true,
        NodeKind::Agent(node) => &node.attributes,
        NodeKind::Command(node) => &node.attributes,
        NodeKind::Plugin(node) => &node.attributes,
        NodeKind::Projection(node) => &node.attributes,
        NodeKind::Sleep(node) => &node.attributes,
        NodeKind::Registry(node) => match &node.plugin {
            Some(plugin) => &plugin.attributes,
            None => &node.attributes,
        },
    };
    attributes.get("sandbox").is_some_and(container_sandbox) || attributes.contains_key("container")
}

pub(crate) fn provision_catalog<'a>(
    inputs: impl IntoIterator<Item = NativeNodeInputs<'a>>,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    provision_catalog_with(inputs, |input, lifecycle| {
        provision_with_runner(input, Arc::new(SystemProcessRunner), false, lifecycle)
    })
}

fn provision_catalog_with<'a>(
    inputs: impl IntoIterator<Item = NativeNodeInputs<'a>>,
    build: impl Fn(
        NativeNodeInputs<'a>,
        Arc<NativeLifecycle>,
    ) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError>,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    let mut result = BTreeMap::new();
    let lifecycle = Arc::new(NativeLifecycle::default());
    for input in inputs {
        lifecycle.enable_execution_state(input.host.state_dir.clone());
        match build(input, lifecycle.clone()) {
            Ok(nodes) => {
                for (key, config) in nodes {
                    if result.insert(key, config).is_some() {
                        return Err(NativeNodeError::InvalidPayload);
                    }
                }
            }
            Err(error) => eprintln!("native nodes omitted for workflow: {error}"),
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests;
