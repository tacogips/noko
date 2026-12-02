//! Fail-closed configuration of native container nodes for CLI composition.

use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_clock::Clock;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_redact::Redactor;
#[cfg(any(target_os = "linux", target_os = "macos"))]
use noko_sandbox::ContainerRuntime;
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRegistry, EnvMap, HostPaths,
    NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy, WorkflowContainer,
};
use noko_workflow::{
    model::{
        NodeId, NodeKind, WorkflowDefinition,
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
}

/// All fields are trusted host inputs; workflow payloads never confer authority.
pub(crate) struct NativeNodeInputs<'a> {
    pub definition: &'a WorkflowDefinition,
    pub payloads: &'a NodePayloads,
    pub inventory: &'a ContainerInventory,
    pub registry: &'a ContainerRegistry,
    pub env: &'a EnvMap,
    pub host: &'a HostPaths,
    pub pool: Arc<AdmissionPool>,
    pub clock: Arc<dyn Clock>,
    pub identity: &'a str,
    /// Nodes for which the host retains a trusted broker authority.
    #[cfg(target_os = "linux")]
    pub linux_broker_nodes: BTreeSet<NodeId>,
}

pub(crate) fn provision(
    input: NativeNodeInputs<'_>,
) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
    provision_with_runner(
        input,
        Arc::new(SystemProcessRunner),
        false,
        &BTreeSet::new(),
        Arc::new(NativeLifecycle::default()),
    )
}

#[cfg(test)]
pub(crate) fn provision_test(
    input: NativeNodeInputs<'_>,
    runner: Arc<dyn ProcessRunner>,
) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
    provision_with_runner(
        input,
        runner,
        true,
        &BTreeSet::new(),
        Arc::new(NativeLifecycle::default()),
    )
}

fn provision_with_runner(
    input: NativeNodeInputs<'_>,
    runner: Arc<dyn ProcessRunner>,
    test_admission: bool,
    excluded: &BTreeSet<NodeId>,
    lifecycle: Arc<NativeLifecycle>,
) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
    let mut result = BTreeMap::new();
    let mut seen = BTreeSet::new();
    for node in input
        .definition
        .authored()
        .nodes
        .iter()
        .chain(&input.definition.authored().node_registry)
    {
        if excluded.contains(&node.id) || !seen.insert(node.id.clone()) {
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
            NodeKind::Registry(r) if r.plugin.is_none() && kind == Some("container") => {}
            NodeKind::Command(_) if container_command => {}
            _ => return Err(NativeNodeError::InvalidPayload),
        }
        let (argv, target, environment, working_directory) = match kind {
            Some("container") => {
                let exec = decode_container(
                    payload
                        .get("container")
                        .cloned()
                        .ok_or(NativeNodeError::InvalidPayload)?,
                )
                .map_err(|_| NativeNodeError::InvalidPayload)?;
                let resolved = input
                    .registry
                    .resolve_workflow_execution(&exec, input.env, input.inventory)
                    .map_err(|_| NativeNodeError::ContainerGuard)?;
                let target = match resolved {
                    WorkflowContainer::Resolved(target) => target,
                    _ => return Err(NativeNodeError::ContainerGuard),
                };
                (
                    exec.command,
                    target,
                    exec.environment,
                    exec.working_directory,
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
                let sandbox = serde_json::from_value(
                    sandbox.cloned().ok_or(NativeNodeError::InvalidPayload)?,
                )
                .map_err(|_| NativeNodeError::InvalidPayload)?;
                let target = match input
                    .registry
                    .resolve_workflow_sandbox(&sandbox, input.env, input.inventory)
                    .map_err(|_| NativeNodeError::ContainerGuard)?
                {
                    Some(WorkflowContainer::Resolved(target)) => target,
                    _ => return Err(NativeNodeError::ContainerGuard),
                };
                let mut argv = vec![exec.executable];
                argv.extend(exec.arguments);
                (argv, target, exec.environment, exec.working_directory)
            }
            _ => return Err(NativeNodeError::InvalidPayload),
        };
        if argv.is_empty()
            || argv.len() > 1024
            || argv
                .iter()
                .any(|arg| arg.len() > 32768 || arg.contains('\0'))
            || argv[0].is_empty()
            || !std::path::Path::new(&argv[0]).is_absolute()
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
        #[cfg(target_os = "linux")]
        let admitted = input.linux_broker_nodes.contains(&node.id)
            && matches!(
                target.runtime(),
                ContainerRuntime::Docker | ContainerRuntime::Podman
            );
        #[cfg(target_os = "macos")]
        let admitted = target.runtime() == ContainerRuntime::AppleContainer;
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        let admitted = false;
        if !admitted && !(cfg!(test) && test_admission) {
            return Err(NativeNodeError::ContainerGuard);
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
                node.id.clone(),
                NativeHostConfig {
                    command,
                    policy: SandboxPolicy {
                        backend: SandboxBackend::Container,
                        ipc: SandboxIpcProfile::GeneralCommand,
                        network: NetworkPolicy::Denied,
                        working_dir: input.host.state_dir.clone(),
                        read_paths: vec![],
                        write_paths: vec![],
                        credential_paths: vec![],
                        environment: environment.into_iter().collect(),
                    },
                    host: input.host.clone(),
                    container: Some(target),
                    container_limits: ContainerLimits::default(),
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
) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
    provision_catalog_with(inputs, |input, excluded, lifecycle| {
        provision_with_runner(
            input,
            Arc::new(SystemProcessRunner),
            false,
            excluded,
            lifecycle,
        )
    })
}

fn provision_catalog_with<'a>(
    inputs: impl IntoIterator<Item = NativeNodeInputs<'a>>,
    build: impl Fn(
        NativeNodeInputs<'a>,
        &BTreeSet<NodeId>,
        Arc<NativeLifecycle>,
    ) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError>,
) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
    let inputs: Vec<_> = inputs.into_iter().collect();
    let mut seen = BTreeSet::new();
    let mut collisions = BTreeSet::new();
    for input in &inputs {
        let mut local = BTreeSet::new();
        for node in input
            .definition
            .authored()
            .nodes
            .iter()
            .chain(&input.definition.authored().node_registry)
        {
            if local.insert(node.id.clone()) && !seen.insert(node.id.clone()) {
                collisions.insert(node.id.clone());
            }
        }
    }
    for id in &collisions {
        eprintln!("native node {id} excluded: ambiguous across workflows");
    }
    let mut result = BTreeMap::new();
    let lifecycle = Arc::new(NativeLifecycle::default());
    for input in inputs {
        match build(input, &collisions, lifecycle.clone()) {
            Ok(nodes) => {
                for (id, config) in nodes {
                    if !collisions.contains(&id) {
                        result.insert(id, config);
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
