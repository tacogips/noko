//! Container storage CLI configuration and reporting.
use super::{Command, Composition};
use noko_sandbox::container_storage::SystemStorageVolumes;
use tokio_util::sync::CancellationToken;

pub(super) async fn run(
    command: &Command,
    ctx: &Composition,
    cancel: CancellationToken,
) -> Result<(), String> {
    let workspace = command
        .value("working-dir")
        .map_or_else(|| ctx.cwd.clone(), Into::into);
    let policy = crate::composition::execution::container::storage_policy(ctx, &workspace)
        .map_err(super::super::runtime_error)?;
    let registry = noko_sandbox::ContainerRegistry::load(&ctx.app_root)
        .map_err(super::super::runtime_error)?;
    let store = noko_sandbox::ContainerRegistryStore::open(&ctx.app_root)
        .map_err(super::super::runtime_error)?;
    let inventory =
        crate::composition::execution::container::inventory(ctx, &store, None, cancel.clone())
            .await;
    let overrides = ctx
        .default_container_overrides()
        .map_err(|e| super::super::runtime_error(e.to_string()))?;
    let target = registry
        .resolve(
            &noko_sandbox::ContainerSelection::Default,
            &overrides,
            &inventory,
        )
        .ok();
    let apple = if target
        .as_ref()
        .is_some_and(|t| t.runtime() == noko_sandbox::ContainerRuntime::AppleContainer)
    {
        crate::composition::execution::container::storage_apple_admission(
            ctx,
            &noko_procrun::SystemProcessRunner,
            cancel.clone(),
        )
        .await
        .ok()
        .flatten()
    } else {
        None
    };
    let volume = match target.as_ref() {
        Some(target) => Some(
            noko_sandbox::container_storage::engine_volume(
                target,
                apple.as_deref(),
                &ctx.home,
                policy.command_timeout_seconds,
                &noko_procrun::SystemProcessRunner,
                cancel.clone(),
            )
            .await,
        ),
        None => None,
    };
    let engine_path = volume
        .as_ref()
        .and_then(|v| v.as_ref().ok())
        .unwrap_or(&workspace);
    let mut report = noko_sandbox::container_storage::report(
        target.as_ref(),
        apple.as_deref(),
        &workspace,
        engine_path,
        &policy,
        command.options.contains_key("reclaim"),
        command
            .value("keep-storage-mib")
            .and_then(|v| v.parse().ok()),
        &noko_procrun::SystemProcessRunner,
        &SystemStorageVolumes,
        cancel,
    )
    .await;
    if let Some(Err(error)) = volume {
        if !report.capacity.is_empty() {
            report.capacity.remove(0);
        }
        if report.status != "low" {
            report.status = "unknown";
        }
        report
            .diagnostics
            .push(format!("container data volume unavailable: {error}"));
    }
    if command.value("output") == Some("text") {
        println!("{}", render_text(&report));
    } else {
        if let Some(usage) = &mut report.usage {
            usage.sort_all_objects();
        }
        if let Some(reclaim) = &mut report.reclaim {
            reclaim.sort_all_objects();
        }
        println!(
            "{}",
            serde_json::to_string(&report).map_err(super::super::runtime_error)?
        );
    }
    if report.status == "low" {
        Err("storage: low".into())
    } else {
        Ok(())
    }
}

fn render_text(report: &noko_sandbox::container_storage::ContainerStorageReport) -> String {
    use std::fmt::Write;

    let mut text = format!("Container storage: {}", report.status);
    if let Some(runtime) = report.runtime {
        let name = match runtime {
            noko_sandbox::ContainerRuntime::AppleContainer => "apple-container",
            noko_sandbox::ContainerRuntime::Docker => "docker",
            noko_sandbox::ContainerRuntime::Podman => "podman",
        };
        let _ = write!(text, "\nRuntime: {name}");
    }
    if let Some(minimum) = report.policy.minimum_free_mib {
        let _ = write!(text, "\nMinimum free: {minimum} MiB");
    }
    if let Some(budget) = report.policy.build_cache_budget_mib {
        let _ = write!(text, "\nBuild cache budget: {budget} MiB");
    }
    let _ = write!(
        text,
        "\nCommand timeout: {} seconds",
        report.policy.command_timeout_seconds
    );
    for capacity in &report.capacity {
        let _ = write!(
            text,
            "\n{}: {} bytes available",
            capacity.path, capacity.available_bytes
        );
    }
    if let Some(builder) = report.builder {
        let _ = write!(text, "\nBuilder: {builder}");
    }
    if let Some(usage) = &report.usage {
        let _ = write!(text, "\nRuntime usage: {usage}");
    }
    if let Some(reclaim) = &report.reclaim {
        let _ = write!(text, "\nReclaim: {reclaim}");
    }
    for diagnostic in &report.diagnostics {
        let _ = write!(text, "\n{diagnostic}");
    }
    text
}
