//! Workflow `defaults.containerRuntime`, applied when a container node is prepared.
//!
//! The authored value is accepted by structural validation. It is interpreted
//! only at run time, so an unusable value reports an actionable diagnostic from
//! the host that cannot honor it.

use crate::model::WorkflowDefaults;
use serde_json::Value;

/// Apply the workflow default runner to a `container` declaration.
///
/// A declaration that selects its own runtime, profile, runner kind or runner
/// path is returned unchanged.
///
/// # Errors
/// Returns a message naming the authored value Noko cannot honor.
pub fn apply_container_runtime_default(
    defaults: &WorkflowDefaults,
    mut container: Value,
) -> Result<Value, String> {
    let Some(setting) = defaults
        .attributes
        .get("containerRuntime")
        .filter(|value| !value.is_null())
    else {
        return Ok(container);
    };
    let Some(map) = container.as_object_mut() else {
        return Ok(container);
    };
    if ["runtime", "profile", "runnerKind", "runnerPath"]
        .iter()
        .any(|key| map.contains_key(*key))
    {
        return Ok(container);
    }
    let setting = setting
        .as_object()
        .ok_or("defaults.containerRuntime must be an object with runnerKind")?;
    if let Some(key) = setting
        .keys()
        .find(|key| !matches!(key.as_str(), "runnerKind" | "runnerPath"))
    {
        return Err(format!("defaults.containerRuntime.{key} is not supported"));
    }
    let runtime = match setting.get("runnerKind").map(Value::as_str) {
        None | Some(Some("auto")) => None,
        Some(Some(kind @ ("docker" | "podman" | "apple-container"))) => Some(kind),
        Some(other) => {
            return Err(format!(
                "defaults.containerRuntime.runnerKind {} is not supported; \
                 use docker, podman or apple-container",
                other.unwrap_or("(not a string)")
            ));
        }
    };
    if let Some(runtime) = runtime {
        map.insert("runtime".into(), Value::String(runtime.to_owned()));
        if let Some(path) = setting.get("runnerPath") {
            map.insert("runnerPath".into(), path.clone());
        }
    } else if setting.contains_key("runnerPath") {
        return Err("defaults.containerRuntime.runnerPath requires a runnerKind".into());
    }
    Ok(container)
}

/// A container node payload with the workflow default runner applied, for
/// consumers of the whole payload. Other node payloads are returned unchanged,
/// as is a `build` declaration, which hosts reject on its own.
///
/// # Errors
/// As [`apply_container_runtime_default`].
pub fn effective_container_payload(
    defaults: &WorkflowDefaults,
    payload: &Value,
) -> Result<Value, String> {
    let mut effective = payload.clone();
    if payload.get("nodeType").and_then(Value::as_str) == Some("container")
        && let Some(container) = effective.get_mut("container")
        && container.get("build").is_none()
    {
        *container = apply_container_runtime_default(defaults, container.take())?;
    }
    Ok(effective)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn defaults(value: Value) -> WorkflowDefaults {
        let mut defaults = WorkflowDefaults::default();
        defaults.attributes.insert("containerRuntime".into(), value);
        defaults
    }

    #[test]
    fn default_runner_fills_only_unselected_containers() {
        let docker = defaults(json!({"runnerKind":"docker"}));
        assert_eq!(
            apply_container_runtime_default(&docker, json!({"image":"a"})).unwrap(),
            json!({"image":"a","runtime":"docker"})
        );
        for own in [
            json!({"runtime":"podman"}),
            json!({"profile":"p"}),
            json!({"runnerKind":"podman"}),
        ] {
            assert_eq!(
                apply_container_runtime_default(&docker, own.clone()).unwrap(),
                own
            );
        }
        let auto = defaults(json!({"runnerKind":"auto"}));
        assert_eq!(
            apply_container_runtime_default(&auto, json!({"image":"a"})).unwrap(),
            json!({"image":"a"})
        );
    }

    #[test]
    fn only_container_node_payloads_receive_the_default() {
        let docker = defaults(json!({"runnerKind":"docker"}));
        let node = json!({"nodeType":"container","container":{"image":"a"}});
        assert_eq!(
            effective_container_payload(&docker, &node).unwrap()["container"]["runtime"],
            "docker"
        );
        for unchanged in [
            json!({"nodeType":"command","container":{"image":"a"}}),
            json!({"nodeType":"container","container":{"build":{}}}),
        ] {
            assert_eq!(
                effective_container_payload(&docker, &unchanged).unwrap(),
                unchanged
            );
        }
    }

    #[test]
    fn unusable_values_name_the_field() {
        for (value, expected) in [
            (json!({"runnerKind":"nerdctl"}), "runnerKind nerdctl"),
            (json!({"other":true}), "containerRuntime.other"),
            (json!("docker"), "must be an object"),
            (json!({"runnerPath":"/x"}), "requires a runnerKind"),
        ] {
            let error = apply_container_runtime_default(&defaults(value), json!({})).unwrap_err();
            assert!(error.contains(expected), "{error}");
        }
    }
}
