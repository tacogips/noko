//! Build the local images of container nodes that author `container.build`.
use super::{
    build::BuildError,
    container::{self, APPLE_RUNNER_HELP, runtime_name},
};
use crate::composition::Composition;
use noko_procrun::ProcessRunner;
use noko_sandbox::{
    ContainerInventory, ContainerRuntime,
    image_build::{ImageBuild, apply_built_image, build_image},
};
use noko_server::builtin_execution::NativeNodeKey;
use noko_workflow::{
    instance::sandbox::{ContainerSelection, Runtime, Sandbox},
    model::{WorkflowDefaults, WorkflowId, execution::decode_container},
    validate::NodePayloads,
};
use serde_json::Value;
use std::{collections::BTreeMap, path::Path};
use tokio_util::sync::CancellationToken;

/// Payloads as provisioning must see them, and the images they now name.
pub(super) struct BuiltImages {
    pub payloads: NodePayloads,
    pub tags: BTreeMap<NativeNodeKey, String>,
}

impl BuiltImages {
    pub(super) fn unchanged(payloads: &NodePayloads) -> Self {
        Self {
            payloads: payloads.clone(),
            tags: BTreeMap::new(),
        }
    }
}

/// Whether this process has not yet reported the image of this node.
fn first_report(node: &str, tag: &str) -> bool {
    static REPORTED: std::sync::Mutex<std::collections::BTreeSet<(String, String)>> =
        std::sync::Mutex::new(std::collections::BTreeSet::new());
    REPORTED
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .insert((node.to_owned(), tag.to_owned()))
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn prepare(
    ctx: &Composition,
    workflow: &WorkflowId,
    defaults: &WorkflowDefaults,
    payloads: &NodePayloads,
    workflow_directory: &Path,
    workspace: &Path,
    inventory: &mut ContainerInventory,
    runner: &dyn ProcessRunner,
) -> Result<BuiltImages, BuildError> {
    let mut built = BuiltImages::unchanged(payloads);
    for (node, payload) in &mut built.payloads {
        let Some(build) = payload
            .pointer("/container/build")
            .and_then(Value::as_object)
            .cloned()
        else {
            continue;
        };
        let reject = |message: String| {
            BuildError::Usage(format!(
                "container node {}: container.build: {message}",
                node.as_str()
            ))
        };
        let text = |key: &str| build.get(key).and_then(Value::as_str);
        if build
            .keys()
            .any(|key| !matches!(key.as_str(), "contextPath" | "containerfilePath"))
        {
            return Err(reject(
                "only contextPath and containerfilePath are supported".into(),
            ));
        }
        let context =
            text("contextPath").ok_or_else(|| reject("contextPath is required".into()))?;
        // Decode what would run before spending a build on it.
        let mut planned = payload.clone();
        apply_built_image(&mut planned, "noko-build:planned");
        let execution = planned
            .get("container")
            .cloned()
            .ok_or_else(|| reject("container is required".into()))
            .and_then(|authored| {
                noko_workflow::container_defaults::apply_container_runtime_default(
                    defaults, authored,
                )
                .and_then(decode_container)
                .map_err(|error| reject(format!("the node cannot run after a build: {error}")))
            })?;
        let Some(ContainerSelection::Runtime {
            runtime,
            runner_path,
            ..
        }) = execution.container_selection()
        else {
            return Err(reject(
                "set container.runtime or defaults.containerRuntime.runnerKind".into(),
            ));
        };
        let runtime = match runtime {
            Runtime::Docker => ContainerRuntime::Docker,
            Runtime::Podman => ContainerRuntime::Podman,
            Runtime::AppleContainer => ContainerRuntime::AppleContainer,
            _ => return Err(reject("a concrete container runtime is required".into())),
        };
        let name = runtime_name(runtime);
        let apple = runtime == ContainerRuntime::AppleContainer;
        let admitted_cli = if apple {
            crate::composition::apple::configured_cli_path(ctx)
                .map_err(|error| reject(error.to_string()))?
        } else {
            None
        };
        let runner_path = match runner_path {
            Some(path) => Some(path.into()),
            None if apple => admitted_cli.clone(),
            None => container::find_path(ctx, name),
        };
        let Some(runner_path) = runner_path.filter(|path| path.is_file()) else {
            let help = if apple {
                APPLE_RUNNER_HELP.to_owned()
            } else {
                format!("install {name} on PATH or set runnerPath")
            };
            return Err(reject(format!(
                "no {name} runtime is available to build the image: {help}"
            )));
        };
        if let Some(message) = container::platform_refusal(runtime) {
            return Err(reject(message));
        }
        let endpoint = container::engine_endpoint(&ctx.env, runtime).map_err(&reject)?;
        let mut admission = None;
        if apple {
            // Only the verified CLI may build or run Apple Container images.
            admission = crate::composition::apple::admission(ctx, runner, CancellationToken::new())
                .await
                .map_err(|error| reject(error.to_string()))?;
            if admission.is_none() || runner_path.canonicalize().ok() != admitted_cli {
                return Err(reject(format!(
                    "the Apple container runner is not admitted: {APPLE_RUNNER_HELP}"
                )));
            }
        }
        // The storage check and the run must use the engine of the build.
        record_endpoint(inventory, runtime, endpoint.as_deref()).map_err(&reject)?;
        // Check free space on the engine's volume before spending it.
        let policy = container::storage_policy(ctx, workspace).map_err(&reject)?;
        let target = inventory
            .build_target(runtime, &runner_path)
            .map_err(|error| reject(error.to_string()))?;
        container::ensure_storage_capacity(
            ctx,
            &target,
            admission.as_deref(),
            workspace,
            &policy,
            "image build",
            runner,
            CancellationToken::new(),
        )
        .await
        .map_err(|error| reject(error.to_string()))?;
        let root = workflow_directory
            .canonicalize()
            .map_err(|_| reject("workflow directory is unavailable".into()))?;
        let image = build_image(
            ImageBuild {
                runtime,
                runner_path: &runner_path,
                root: &root,
                context,
                endpoint: endpoint.as_deref(),
                containerfile: text("containerfilePath"),
                client_environment: container::client_environment(&ctx.env),
            },
            runner,
            CancellationToken::new(),
        )
        .await
        .map_err(|error| reject(error.to_string()))?;
        // One run composes the workflow more than once; say it once.
        if first_report(node.as_str(), &image.tag) {
            eprintln!(
                "container node {}: {} image {}",
                node.as_str(),
                if image.cached { "reused" } else { "built" },
                image.tag
            );
        }
        if !apple {
            // Apple images are inventoried with the other explicit selections.
            inventory
                .add_image(runtime, runner_path, image.tag.clone())
                .map_err(|error| reject(error.to_string()))?;
        }
        apply_built_image(payload, &image.tag);
        built.tags.insert(
            NativeNodeKey {
                workflow: workflow.clone(),
                node: node.clone(),
            },
            image.tag,
        );
    }
    explicit_images(
        ctx,
        defaults,
        payloads,
        inventory,
        runner,
        container::platform_refusal,
    )
    .await?;
    Ok(built)
}

/// Give an inventory that has none the endpoint this operation selected.
fn record_endpoint(
    inventory: &mut ContainerInventory,
    runtime: ContainerRuntime,
    endpoint: Option<&str>,
) -> Result<(), String> {
    match endpoint {
        Some(endpoint) if inventory.endpoint(runtime).is_none() => inventory
            .set_endpoint(runtime, endpoint)
            .map_err(|error| error.to_string()),
        _ => Ok(()),
    }
}

/// Inventory Docker and Podman images that nodes name explicitly and that are
/// already on the selected engine. Nothing is pulled. `refusal` is
/// [`container::platform_refusal`]; a refused engine is never probed.
async fn explicit_images(
    ctx: &Composition,
    defaults: &WorkflowDefaults,
    payloads: &NodePayloads,
    inventory: &mut ContainerInventory,
    runner: &dyn ProcessRunner,
    refusal: fn(ContainerRuntime) -> Option<String>,
) -> Result<(), BuildError> {
    for (node, payload) in payloads {
        // Built images are already inventoried; this covers authored ones.
        if payload.pointer("/container/build").is_some() {
            continue;
        }
        let execution = payload.get("container").and_then(|authored| {
            noko_workflow::container_defaults::apply_container_runtime_default(
                defaults,
                authored.clone(),
            )
            .and_then(decode_container)
            .ok()
        });
        // A container command names its image in `sandbox.container`.
        let sandbox = noko_workflow::guest_bundle::is_container_command(payload)
            .then(|| payload.get("sandbox"))
            .flatten()
            .and_then(|value| serde_json::from_value::<Sandbox>(value.clone()).ok());
        let selection = match (&execution, &sandbox) {
            (Some(execution), _) => execution.container_selection(),
            (None, Some(sandbox)) => sandbox.container_selection(),
            (None, None) => None,
        };
        let Some(ContainerSelection::Runtime {
            runtime,
            image: Some(image),
            runner_path,
        }) = selection
        else {
            continue;
        };
        let (runtime, selectors) = match runtime {
            Runtime::Docker => (ContainerRuntime::Docker, "DOCKER_HOST or DOCKER_CONTEXT"),
            Runtime::Podman => (ContainerRuntime::Podman, "CONTAINER_HOST"),
            // Apple images are inventoried by `include_explicit_apple`.
            _ => continue,
        };
        let name = runtime_name(runtime);
        let reject = |message: String| {
            BuildError::Usage(format!("container node {}: {message}", node.as_str()))
        };
        if let Some(message) = refusal(runtime) {
            return Err(reject(message));
        }
        let Some(path) = runner_path
            .map(std::path::PathBuf::from)
            .or_else(|| container::find_path(ctx, name))
            .filter(|path| path.is_file())
        else {
            return Err(reject(format!(
                "no {name} runtime is available: install {name} on PATH or set runnerPath"
            )));
        };
        let endpoint = container::engine_endpoint(&ctx.env, runtime).map_err(&reject)?;
        let mut spec = noko_procrun::CommandSpec::new(&path);
        spec.args = noko_sandbox::engine_arguments(runtime, endpoint.as_deref());
        spec.args
            .extend(["image".into(), "inspect".into(), "--".into(), image.into()]);
        spec.inherit_env = false;
        spec.env = container::client_environment(&ctx.env);
        spec.deadline = std::time::SystemTime::now()
            .checked_add(std::time::Duration::from_secs(30))
            .map(Into::into);
        spec.output_limit = Some(1024 * 1024);
        let present = runner
            .run(spec, CancellationToken::new())
            .await
            .is_ok_and(|result| result.exit_code == 0 && !result.signaled);
        if !present {
            return Err(reject(format!(
                "image {image} is not available on the selected {name} engine; start the \
                 engine, set {selectors} for a non-default socket, or pull the image first"
            )));
        }
        record_endpoint(inventory, runtime, endpoint.as_deref()).map_err(&reject)?;
        inventory
            .add_image(runtime, path, image.to_owned())
            .map_err(|error| reject(error.to_string()))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
