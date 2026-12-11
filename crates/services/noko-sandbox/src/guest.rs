//! Authored container node settings mapped onto the container launch path, and
//! the engine selection shared by image builds, probes and launches.
//!
//! Host authority is never widened here: network access stays denied, the
//! working directory and scratch space exist only inside the container, and
//! resource requests are bounded.

use std::path::{Component, Path};

use noko_workflow::model::execution::ContainerExecution;
use serde_json::{Map, Value};

use crate::{ContainerLimits, ContainerRuntime};

/// The Docker engine used when the operator selects no endpoint.
pub const DEFAULT_DOCKER_ENDPOINT: &str = "unix:///var/run/docker.sock";

// The largest requests an authored node may make of the host.
const MAX_CPUS: u64 = 4;
const MAX_MEMORY_MIB: u64 = 4096;
const MAX_PIDS: u64 = 512;
const DEFAULT_WORKSPACE: &str = "/workspace";

/// Settings that exist only inside the container. None of them names a host path.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GuestSettings {
    /// Absolute working directory inside the image.
    pub working_dir: Option<String>,
    /// Absolute path of an empty, discarded workspace.
    pub scratch: Option<String>,
    /// Bundle files delivered read-only to the fixed bundle directory.
    pub bundle: Option<std::sync::Arc<noko_workflow::guest_bundle::GuestBundle>>,
}

/// The global arguments that select the engine of `runtime`.
#[must_use]
pub fn engine_arguments(runtime: ContainerRuntime, endpoint: Option<&str>) -> Vec<String> {
    match (runtime, endpoint) {
        (ContainerRuntime::Docker, endpoint) => vec![format!(
            "--host={}",
            endpoint.unwrap_or(DEFAULT_DOCKER_ENDPOINT)
        )],
        (ContainerRuntime::Podman, None) => vec!["--remote=false".into()],
        (ContainerRuntime::Podman, Some(endpoint)) => {
            vec!["--remote=true".into(), format!("--url={endpoint}")]
        }
        (ContainerRuntime::AppleContainer, _) => Vec::new(),
    }
}

/// Map `networkPolicy`, `resources`, `workspace` and `workingDirectory`.
///
/// # Errors
/// A message naming the field the host cannot honor and what to write instead.
pub fn container_node_settings(
    execution: &ContainerExecution,
    mut limits: ContainerLimits,
) -> Result<(ContainerLimits, GuestSettings), String> {
    network(execution.network_policy.as_ref())?;
    resources(execution.resources.as_ref(), &mut limits)?;
    let working_dir = match execution.working_directory.as_deref() {
        None => None,
        Some(path) => Some(
            guest_directory(path)
                .ok_or("container.workingDirectory must be an absolute path inside the image")?,
        ),
    };
    let scratch = workspace(execution.workspace.as_ref())?;
    Ok((
        limits,
        GuestSettings {
            working_dir,
            scratch,
            bundle: None,
        },
    ))
}

fn network(value: Option<&Value>) -> Result<(), String> {
    match value {
        None | Some(Value::Null) => Ok(()),
        Some(Value::String(policy))
            if matches!(policy.as_str(), "disabled" | "denied" | "none") =>
        {
            Ok(())
        }
        Some(_) => Err(
            "container.networkPolicy: container nodes run without network access; \
             use \"disabled\" or remove the field"
                .into(),
        ),
    }
}

fn object<'a>(
    value: Option<&'a Value>,
    field: &str,
    keys: &[&str],
) -> Result<Option<&'a Map<String, Value>>, String> {
    let map = match value {
        None | Some(Value::Null) => return Ok(None),
        Some(Value::Object(map)) => map,
        Some(_) => return Err(format!("container.{field} must be an object")),
    };
    if let Some(key) = map.keys().find(|key| !keys.contains(&key.as_str())) {
        return Err(format!(
            "container.{field}.{key} is not supported; use only {}",
            keys.join(", ")
        ));
    }
    Ok(Some(map))
}

fn resources(value: Option<&Value>, limits: &mut ContainerLimits) -> Result<(), String> {
    let Some(map) = object(value, "resources", &["cpuMax", "memoryMaxMb", "pidsMax"])? else {
        return Ok(());
    };
    let bounded = |key: &str, minimum: u64, maximum: u64| match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .filter(|n| (minimum..=maximum).contains(n))
            .map(Some)
            .ok_or_else(|| {
                format!(
                    "container.resources.{key} must be a whole number from {minimum} to {maximum}"
                )
            }),
    };
    if let Some(value) = bounded("cpuMax", 1, MAX_CPUS)? {
        limits.cpus = u8::try_from(value).map_err(|_| "container.resources.cpuMax")?;
    }
    if let Some(value) = bounded("memoryMaxMb", 64, MAX_MEMORY_MIB)? {
        limits.memory_mib = u32::try_from(value).map_err(|_| "container.resources.memoryMaxMb")?;
    }
    if let Some(value) = bounded("pidsMax", 16, MAX_PIDS)? {
        limits.pids = u16::try_from(value).map_err(|_| "container.resources.pidsMax")?;
    }
    Ok(())
}

fn workspace(value: Option<&Value>) -> Result<Option<String>, String> {
    let Some(map) = object(value, "workspace", &["mode", "mountPath"])? else {
        return Ok(None);
    };
    if map.get("mode").and_then(Value::as_str) != Some("ephemeral") {
        return Err(
            "container.workspace.mode: only \"ephemeral\" is supported; host directories are \
             not shared with container nodes"
                .into(),
        );
    }
    let path = match map.get("mountPath") {
        None | Some(Value::Null) => DEFAULT_WORKSPACE,
        Some(value) => value.as_str().unwrap_or_default(),
    };
    guest_directory(path)
        .filter(|path| mountable(path))
        .map(Some)
        .ok_or_else(|| {
            "container.workspace.mountPath must be an absolute directory such as /workspace, \
             outside /, /proc, /sys, /dev and engine sockets"
                .into()
        })
}

/// A normalized absolute path inside the container.
fn guest_directory(path: &str) -> Option<String> {
    let parsed = Path::new(path);
    (path.len() <= 4096
        && parsed.is_absolute()
        && !path.chars().any(char::is_control)
        && parsed
            .components()
            .all(|part| matches!(part, Component::RootDir | Component::Normal(_))))
    .then(|| {
        parsed
            .components()
            .collect::<std::path::PathBuf>()
            .to_string_lossy()
            .into_owned()
    })
}

fn mountable(path: &str) -> bool {
    let path = Path::new(path);
    path != Path::new("/")
        && !path
            .to_string_lossy()
            .chars()
            .any(|c| matches!(c, ':' | ',' | '"' | '='))
        && ["/proc", "/sys", "/dev", "/run", "/var/run"]
            .iter()
            .all(|reserved| !path.starts_with(reserved) && !Path::new(reserved).starts_with(path))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::model::execution::decode_container;
    use serde_json::json;

    fn settings(value: Value) -> Result<(ContainerLimits, GuestSettings), String> {
        container_node_settings(
            &decode_container(value).unwrap(),
            ContainerLimits::default(),
        )
    }

    #[test]
    fn riela_fields_map_to_limits_and_guest_paths() {
        let (limits, guest) = settings(json!({"networkPolicy":"disabled",
            "workingDirectory":"/app", "workspace":{"mode":"ephemeral","mountPath":"/workspace"},
            "resources":{"cpuMax":2,"memoryMaxMb":256,"pidsMax":64}}))
        .unwrap();
        assert_eq!((limits.cpus, limits.memory_mib, limits.pids), (2, 256, 64));
        assert_eq!(guest.working_dir.as_deref(), Some("/app"));
        assert_eq!(guest.scratch.as_deref(), Some("/workspace"));
        let (limits, guest) = settings(json!({})).unwrap();
        assert_eq!(limits.memory_mib, ContainerLimits::default().memory_mib);
        assert_eq!(guest, GuestSettings::default());
    }

    #[test]
    fn unsafe_or_unknown_values_name_the_field() {
        for (value, field) in [
            (json!({"networkPolicy":"egress-allowed"}), "networkPolicy"),
            (json!({"networkPolicy":true}), "networkPolicy"),
            (json!({"resources":{"cpuMax":0.5}}), "cpuMax"),
            (json!({"resources":{"memoryMaxMb":65536}}), "memoryMaxMb"),
            (json!({"resources":{"pidsMax":1}}), "pidsMax"),
            (json!({"resources":{"gpu":1}}), "resources.gpu"),
            (json!({"resources":"large"}), "resources"),
            (json!({"workspace":{"mode":"host"}}), "workspace.mode"),
            (
                json!({"workspace":{"mode":"ephemeral","mountPath":"/"}}),
                "mountPath",
            ),
            (
                json!({"workspace":{"mode":"ephemeral","mountPath":"/proc/x"}}),
                "mountPath",
            ),
            (
                json!({"workspace":{"mode":"ephemeral","mountPath":"/a:ro"}}),
                "mountPath",
            ),
            (json!({"workingDirectory":"app"}), "workingDirectory"),
            (json!({"workingDirectory":"/a/../b"}), "workingDirectory"),
        ] {
            let error = settings(value.clone()).unwrap_err();
            assert!(error.contains(field), "{value}: {error}");
        }
    }

    #[test]
    fn engine_selection_is_explicit() {
        use ContainerRuntime::{AppleContainer, Docker, Podman};
        assert_eq!(
            engine_arguments(Docker, None),
            ["--host=unix:///var/run/docker.sock"]
        );
        assert_eq!(
            engine_arguments(Docker, Some("unix:///x.sock")),
            ["--host=unix:///x.sock"]
        );
        assert_eq!(engine_arguments(Podman, None), ["--remote=false"]);
        assert_eq!(
            engine_arguments(Podman, Some("unix:///p.sock")),
            ["--remote=true", "--url=unix:///p.sock"]
        );
        assert!(engine_arguments(AppleContainer, None).is_empty());
    }
}
