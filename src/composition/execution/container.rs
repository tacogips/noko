//! Container inventory and workflow admission.
use crate::composition::Composition;
use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
use noko_sandbox::{
    ContainerInventory, ContainerRegistryStore, ContainerRuntime, DefaultSelection,
};
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;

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
    let mut inventory = ContainerInventory::default();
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
    let target = if let Some(name) = name {
        profile_target(name)
    } else if let Some(name) = ctx.env.get("NOKO_DEFAULT_CONTAINER_PROFILE") {
        profile_target(name).and_then(|(runtime, image, runner)| {
            if ctx
                .env
                .get("NOKO_DEFAULT_CONTAINER_RUNTIME")
                .is_some_and(|r| parse_runtime(r).ok() != Some(runtime))
            {
                return None;
            }
            Some((
                runtime,
                ctx.env
                    .get("NOKO_DEFAULT_CONTAINER_IMAGE")
                    .cloned()
                    .unwrap_or(image),
                runner,
            ))
        })
    } else {
        let existing = stored();
        let runtime = match ctx.env.get("NOKO_DEFAULT_CONTAINER_RUNTIME") {
            Some(value) => parse_runtime(value).ok(),
            None => existing.as_ref().map(|entry| entry.0),
        };
        runtime.and_then(|runtime| {
            let same = existing.filter(|entry| entry.0 == runtime);
            let image = ctx
                .env
                .get("NOKO_DEFAULT_CONTAINER_IMAGE")
                .cloned()
                .or_else(|| same.as_ref().map(|entry| entry.1.clone()))?;
            Some((runtime, image, same.and_then(|entry| entry.2)))
        })
    };
    if let Some((runtime, image, runner)) = target {
        // Apple is deliberately not admitted; a synthetic inventory entry lets
        // registry validation finish before the explicit admission check.
        let runner = runner
            .or_else(|| find_path(ctx, runtime_name(runtime)))
            .or_else(|| {
                (runtime == ContainerRuntime::AppleContainer)
                    .then(|| PathBuf::from("/noko-apple-container"))
            });
        if let Some(runner) = runner {
            let available = if runtime == ContainerRuntime::AppleContainer {
                true
            } else {
                let mut spec = CommandSpec::new(&runner);
                spec.args = vec!["image".into(), "inspect".into(), image.clone()];
                spec.deadline = std::time::SystemTime::now()
                    .checked_add(std::time::Duration::from_secs(5))
                    .map(Into::into);
                spec.stdout_limit = Some(65536);
                spec.stderr_limit = Some(65536);
                SystemProcessRunner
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
fn find_path(ctx: &Composition, name: &str) -> Option<PathBuf> {
    ctx.env
        .get("PATH")
        .into_iter()
        .flat_map(|path| std::env::split_paths(path))
        .filter(|p| p.is_absolute())
        .map(|p| p.join(name))
        .find(|p| p.is_file())
}

/// Add synthetic inventory for explicit Apple runtime selections. It is used only
/// after registry validation and never launches the synthetic executable.
pub(crate) fn include_explicit_apple(
    ctx: &Composition,
    definition: &noko_workflow::model::WorkflowDefinition,
    registry: &noko_sandbox::ContainerRegistry,
    inventory: &mut ContainerInventory,
    env: &noko_sandbox::EnvMap,
) {
    use noko_workflow::instance::sandbox::{ContainerSelection, Runtime};
    use noko_workflow::model::NodeKind;
    let default = registry
        .resolve(&noko_sandbox::ContainerSelection::Default, env, inventory)
        .ok()
        .filter(|target| target.runtime() == ContainerRuntime::AppleContainer);
    let fallback = default
        .as_ref()
        .map(|target| target.runner_path().to_owned())
        .unwrap_or_else(|| PathBuf::from("/noko-apple-container"));
    let store = ContainerRegistryStore::open(&ctx.app_root).ok();
    let mut entries = std::collections::BTreeMap::<PathBuf, Vec<String>>::new();
    if let Some(target) = &default {
        entries
            .entry(target.runner_path().to_owned())
            .or_default()
            .push(target.image().to_owned());
    }
    let mut add = |selection: Option<ContainerSelection<'_>>| {
        let (runner, image) = match selection {
            Some(ContainerSelection::Runtime {
                runtime: Runtime::AppleContainer,
                image: Some(image),
                runner_path,
            }) => (
                runner_path
                    .map(PathBuf::from)
                    .unwrap_or_else(|| fallback.clone()),
                image.to_owned(),
            ),
            Some(ContainerSelection::Profile {
                name,
                image,
                runner_path,
            }) => {
                let Some(profile) = store.as_ref().and_then(|store| store.show(name)) else {
                    return;
                };
                if profile.runtime != ContainerRuntime::AppleContainer {
                    return;
                }
                (
                    runner_path
                        .map(PathBuf::from)
                        .or(profile.runner_path)
                        .unwrap_or_else(|| fallback.clone()),
                    image.map(str::to_owned).unwrap_or(profile.image),
                )
            }
            _ => return,
        };
        entries.entry(runner).or_default().push(image);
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
            add(sandbox.container_selection());
        }
        if matches!(node.kind, NodeKind::Container(_))
            && let Some(execution) = attributes
                .get("container")
                .and_then(|v| noko_workflow::model::execution::decode_container(v.clone()).ok())
        {
            add(execution.container_selection());
        }
    }
    for (runner, images) in entries {
        let _ = inventory.register(ContainerRuntime::AppleContainer, runner, images);
    }
    if default.is_some() {
        let _ = inventory.set_preferred_runner(ContainerRuntime::AppleContainer, &fallback);
    }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum ContainerPrecheckError {
    #[error("container selection or engine is not admitted")]
    NativeNotAdmitted,
    #[error("Apple Container is not admitted on this host: {0}")]
    AppleNotAdmitted(&'static str),
    #[error("invalid sandbox declaration")]
    InvalidSandbox,
    #[error(transparent)]
    Unavailable(#[from] noko_sandbox::WorkflowContainerError),
}

#[derive(Debug, Default)]
pub(crate) struct ContainerUse {
    pub apple: bool,
}

/// Resolve container selections before a session is created.
pub(crate) fn precheck(
    definition: &noko_workflow::model::WorkflowDefinition,
    registry: &noko_sandbox::ContainerRegistry,
    inventory: &ContainerInventory,
    env: &noko_sandbox::EnvMap,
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
            let result = registry.resolve_workflow_sandbox(&sandbox, env, inventory);
            if matches!(selection, Some(ContainerSelection::Default)) {
                if matches!(result?, Some(WorkflowContainer::Resolved(target)) if target.runtime() == ContainerRuntime::AppleContainer)
                {
                    used.apple = true;
                }
            } else if matches!(result, Ok(Some(WorkflowContainer::Resolved(target))) if target.runtime() == ContainerRuntime::AppleContainer)
            {
                used.apple = true;
            }
        }
        if matches!(node.kind, NodeKind::Container(_))
            && let Some(value) = attributes.get("container")
            && let Ok(execution) = noko_workflow::model::execution::decode_container(value.clone())
        {
            let selection = execution.container_selection();
            let result = registry.resolve_workflow_execution(&execution, env, inventory);
            if matches!(selection, Some(ContainerSelection::Default)) {
                if matches!(result?, WorkflowContainer::Resolved(target) if target.runtime() == ContainerRuntime::AppleContainer)
                {
                    used.apple = true;
                }
            } else if matches!(result, Ok(WorkflowContainer::Resolved(target)) if target.runtime() == ContainerRuntime::AppleContainer)
            {
                used.apple = true;
            }
        }
    }
    Ok(used)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn container_precheck_default_unavailable() {
        let workflow = serde_json::from_value(serde_json::json!({
            "id":"w", "nodes":[{"id":"n", "kind":"agent", "sandbox":{"backend":"container"}}]
        }))
        .unwrap();
        let workflow = noko_workflow::model::WorkflowDefinition::materialize(workflow).unwrap();
        let registry = noko_sandbox::ContainerRegistry::parse_toml("").unwrap();
        assert!(matches!(
            precheck(
                &workflow,
                &registry,
                &ContainerInventory::default(),
                &Default::default()
            ),
            Err(ContainerPrecheckError::Unavailable(_))
        ));
        let plain = serde_json::from_value(serde_json::json!({
            "id":"w", "nodes":[{"id":"n", "kind":"agent"}]
        }))
        .unwrap();
        let plain = noko_workflow::model::WorkflowDefinition::materialize(plain).unwrap();
        assert!(
            precheck(
                &plain,
                &registry,
                &ContainerInventory::default(),
                &Default::default()
            )
            .is_ok()
        );
    }
}
