//! Container storage inspection and pre-dispatch capacity checks.
use crate::{AppleContainerAdmission, ContainerRuntime, ResolvedContainer};
use noko_procrun::{CommandSpec, ProcessRunner};
use serde::{Deserialize, Serialize};
use std::{
    path::Path,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

/// Storage policy supplied by the composition root.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContainerStoragePolicy {
    #[serde(rename = "minimumFreeMiB", skip_serializing_if = "Option::is_none")]
    pub minimum_free_mib: Option<u64>,
    #[serde(
        rename = "buildCacheBudgetMiB",
        skip_serializing_if = "Option::is_none"
    )]
    pub build_cache_budget_mib: Option<u64>,
    pub command_timeout_seconds: u64,
}
impl Default for ContainerStoragePolicy {
    fn default() -> Self {
        Self {
            minimum_free_mib: None,
            build_cache_budget_mib: None,
            command_timeout_seconds: 120,
        }
    }
}
/// Injectable filesystem capacity source.
pub trait StorageVolumes: Send + Sync {
    fn available_bytes(&self, path: &Path) -> Result<u64, String>;
}
/// Host filesystem capacity source.
pub struct SystemStorageVolumes;
impl StorageVolumes for SystemStorageVolumes {
    fn available_bytes(&self, path: &Path) -> Result<u64, String> {
        #[cfg(unix)]
        {
            let stat = rustix::fs::statvfs(path).map_err(|e| e.to_string())?;
            Ok(stat.f_bavail.saturating_mul(stat.f_frsize))
        }
        #[cfg(not(unix))]
        {
            let _ = path;
            Err("filesystem capacity unavailable".into())
        }
    }
}
/// Available space for a filesystem path.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageCapacity {
    pub path: String,
    pub available_bytes: u64,
}
/// Report emitted by storage inspection.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ContainerStorageReport {
    pub status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runtime: Option<ContainerRuntime>,
    pub policy: ContainerStoragePolicy,
    pub capacity: Vec<StorageCapacity>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub builder: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reclaim: Option<serde_json::Value>,
    pub diagnostics: Vec<String>,
}

async fn command(
    target: &ResolvedContainer,
    apple: Option<&AppleContainerAdmission>,
    args: &[&str],
    timeout: u64,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<Vec<u8>, String> {
    let args = args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    let mut spec = if target.runtime() == ContainerRuntime::AppleContainer {
        #[cfg(target_os = "macos")]
        {
            apple
                .ok_or("Apple Container admission unavailable")?
                .storage_command(args)
                .map_err(|e| e.to_string())?
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (apple, args);
            return Err("Apple Container admission unavailable".into());
        }
    } else {
        let mut spec = CommandSpec::new(target.runner_path());
        // Measure and reclaim on the engine the operation will use.
        spec.args = match target.endpoint() {
            Some(endpoint) => crate::engine_arguments(target.runtime(), Some(endpoint)),
            None => Vec::new(),
        };
        spec.args.extend(args);
        spec.inherit_env = false;
        spec
    };
    spec.deadline = SystemTime::now()
        .checked_add(Duration::from_secs(timeout.clamp(1, 3600)))
        .map(Into::into);
    spec.output_limit = Some(1024 * 1024);
    let result = runner.run(spec, cancel).await.map_err(|e| e.to_string())?;
    if result.exit_code != 0 || result.signaled || result.truncated {
        return Err("container command failed".into());
    }
    Ok(result.stdout)
}

/// Discover the data directory used by the selected runtime.
pub async fn engine_volume(
    target: &ResolvedContainer,
    apple: Option<&AppleContainerAdmission>,
    home: &Path,
    timeout: u64,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<std::path::PathBuf, String> {
    if target.runtime() == ContainerRuntime::AppleContainer {
        return Ok(home.join("Library/Application Support/com.apple.container"));
    }
    let bytes = command(
        target,
        apple,
        &["info", "--format", "json"],
        timeout,
        runner,
        cancel,
    )
    .await?;
    let info: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|_| "invalid runtime info response")?;
    let path = match target.runtime() {
        ContainerRuntime::Docker => info.get("DockerRootDir"),
        ContainerRuntime::Podman => info
            .get("store")
            .and_then(|v| v.get("graphRoot").or_else(|| v.get("graphroot"))),
        ContainerRuntime::AppleContainer => None,
    }
    .and_then(|v| v.as_str())
    .ok_or("runtime data volume unavailable")?;
    let path = std::path::PathBuf::from(path);
    if !path.is_absolute() {
        return Err("runtime data volume is not absolute".into());
    }
    // A macOS engine keeps its data inside a virtual machine whose disk image
    // lives under the home directory.
    if cfg!(target_os = "macos") && !path.exists() {
        return Ok(home.to_owned());
    }
    Ok(path)
}

/// Inspect capacity and runtime usage, optionally reclaiming cache.
#[allow(clippy::too_many_arguments)]
pub async fn report(
    target: Option<&ResolvedContainer>,
    apple: Option<&AppleContainerAdmission>,
    workspace: &Path,
    engine_volume: &Path,
    policy: &ContainerStoragePolicy,
    reclaim: bool,
    keep_storage_mib: Option<u64>,
    runner: &dyn ProcessRunner,
    volumes: &dyn StorageVolumes,
    cancel: CancellationToken,
) -> ContainerStorageReport {
    let mut result = ContainerStorageReport {
        status: "ok",
        runtime: target.map(ResolvedContainer::runtime),
        policy: policy.clone(),
        capacity: Vec::new(),
        usage: None,
        builder: None,
        reclaim: None,
        diagnostics: Vec::new(),
    };
    let paths = if target.is_some() {
        vec![engine_volume, workspace]
    } else {
        vec![workspace]
    };
    for path in paths {
        match volumes.available_bytes(path) {
            Ok(available_bytes) => {
                if policy
                    .minimum_free_mib
                    .is_some_and(|m| u128::from(available_bytes) < u128::from(m) * 1024 * 1024)
                {
                    result.status = "low";
                }
                result.capacity.push(StorageCapacity {
                    path: path.to_string_lossy().into_owned(),
                    available_bytes,
                });
            }
            Err(e) => {
                if result.status != "low" {
                    result.status = "unknown";
                }
                result
                    .diagnostics
                    .push(format!("capacity unavailable: {e}"));
            }
        }
    }
    let Some(target) = target else {
        result.diagnostics.push("no container runtime found".into());
        return result;
    };
    let timeout = policy.command_timeout_seconds;
    match command(
        target,
        apple,
        &["system", "df", "--format", "json"],
        timeout,
        runner,
        cancel.clone(),
    )
    .await
    {
        Ok(bytes) => match serde_json::from_slice(&bytes) {
            Ok(value) => result.usage = Some(value),
            Err(_) => result
                .diagnostics
                .push("invalid container usage response".into()),
        },
        Err(e) => result
            .diagnostics
            .push(format!("container usage unavailable: {e}")),
    }
    let keep = keep_storage_mib.or(policy.build_cache_budget_mib);
    if reclaim && keep.is_none() {
        result.diagnostics.push(
            "reclaim skipped: set --keep-storage-mib, [container_storage] build_cache_budget_mib, or NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB"
                .into(),
        );
    }
    if target.runtime() == ContainerRuntime::AppleContainer {
        let builder = match command(
            target,
            apple,
            &["builder", "status", "--format", "json"],
            timeout,
            runner,
            cancel.clone(),
        )
        .await
        {
            Ok(bytes) => {
                let value = serde_json::from_slice::<serde_json::Value>(&bytes).ok();
                if value
                    .as_ref()
                    .and_then(|v| v.as_array())
                    .is_some_and(Vec::is_empty)
                {
                    "absent"
                } else {
                    match value
                        .as_ref()
                        .and_then(|v| v.as_array().and_then(|items| items.first()).or(Some(v)))
                        .and_then(|v| v.get("status").or_else(|| v.get("state")))
                        .and_then(|v| v.as_str())
                    {
                        Some("running") => "running",
                        Some("stopped") => "stopped",
                        Some("absent") => "absent",
                        _ => "unknown",
                    }
                }
            }
            Err(_) => "unknown",
        };
        result.builder = Some(builder);
        if reclaim && keep.is_some() {
            if builder == "running" {
                let keep = format!("{}MiB", keep.unwrap_or_default());
                let first = command(
                    target,
                    apple,
                    &[
                        "exec",
                        "buildkit",
                        "buildctl",
                        "prune",
                        "--all",
                        "--keep-storage",
                        &keep,
                    ],
                    timeout,
                    runner,
                    cancel.clone(),
                )
                .await;
                let clean = if first.is_ok() {
                    command(
                        target,
                        apple,
                        &["clean", "buildkit"],
                        timeout,
                        runner,
                        cancel,
                    )
                    .await
                } else {
                    Err("prune failed".into())
                };
                result.reclaim = Some(serde_json::json!({"success": clean.is_ok()}));
                if let Err(e) = clean {
                    result.diagnostics.push(format!("reclaim failed: {e}"));
                }
            } else {
                result
                    .diagnostics
                    .push("reclaim requires a running builder".into());
            }
        }
    } else if reclaim && keep.is_some() {
        // Never run a destructive prune unless the runtime explicitly advertises support.
        match command(
            target,
            apple,
            &["builder", "prune", "--help"],
            timeout,
            runner,
            cancel.clone(),
        )
        .await
        {
            Ok(help) if String::from_utf8_lossy(&help).contains("--keep-storage") => {
                let keep = format!("{}MiB", keep.unwrap_or_default());
                let outcome = command(
                    target,
                    apple,
                    &["builder", "prune", "--force", "--keep-storage", &keep],
                    timeout,
                    runner,
                    cancel,
                )
                .await;
                result.reclaim = Some(serde_json::json!({"success":outcome.is_ok()}));
                if let Err(e) = outcome {
                    result.diagnostics.push(format!("reclaim failed: {e}"));
                }
            }
            _ => result
                .diagnostics
                .push("reclaim is unsupported for this runtime".into()),
        }
    }
    if reclaim && result.reclaim.is_some() {
        result.capacity.clear();
        result.status = "ok";
        for path in [engine_volume, workspace] {
            match volumes.available_bytes(path) {
                Ok(available_bytes) => {
                    if policy
                        .minimum_free_mib
                        .is_some_and(|m| u128::from(available_bytes) < u128::from(m) * 1024 * 1024)
                    {
                        result.status = "low";
                    }
                    result.capacity.push(StorageCapacity {
                        path: path.to_string_lossy().into_owned(),
                        available_bytes,
                    });
                }
                Err(e) => {
                    if result.status != "low" {
                        result.status = "unknown";
                    }
                    result
                        .diagnostics
                        .push(format!("capacity unavailable after reclaim: {e}"));
                }
            }
        }
    }
    result
}

/// A capacity check denied an operation before it was dispatched.
#[derive(Debug, thiserror::Error)]
#[error("insufficient_disk_space: {operation} was not started")]
pub struct InsufficientDiskSpace {
    /// The operation denied before dispatch.
    pub operation: String,
}

/// Reject a low or unmeasurable capacity before dispatch.
pub fn ensure_capacity(
    report: &ContainerStorageReport,
    operation: &str,
) -> Result<(), InsufficientDiskSpace> {
    if report.policy.minimum_free_mib.is_some() && report.status != "ok" {
        Err(InsufficientDiskSpace {
            operation: operation.to_owned(),
        })
    } else {
        Ok(())
    }
}

/// Measure first and attempt one reclaim only for low capacity with a configured budget.
#[allow(clippy::too_many_arguments)]
pub async fn ensure_capacity_for_target(
    target: &ResolvedContainer,
    apple: Option<&AppleContainerAdmission>,
    workspace: &Path,
    engine_volume: &Path,
    policy: &ContainerStoragePolicy,
    operation: &str,
    runner: &dyn ProcessRunner,
    volumes: &dyn StorageVolumes,
    cancel: CancellationToken,
) -> Result<(), InsufficientDiskSpace> {
    if policy.minimum_free_mib.is_none() {
        return Ok(());
    }
    let mut result = report(
        Some(target),
        apple,
        workspace,
        engine_volume,
        policy,
        false,
        None,
        runner,
        volumes,
        cancel.clone(),
    )
    .await;
    if result.status == "low" && policy.build_cache_budget_mib.is_some() {
        result = report(
            Some(target),
            apple,
            workspace,
            engine_volume,
            policy,
            true,
            policy.build_cache_budget_mib,
            runner,
            volumes,
            cancel,
        )
        .await;
    }
    ensure_capacity(&result, operation)
}
