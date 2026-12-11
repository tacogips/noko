//! Agent node classification and backend resolution for resolved node payloads.
//!
//! Riela treats a missing `nodeType` as an agent node. Noko does the same, but
//! only when a backend can be resolved from the payload pin, the payload backend
//! policy or the workflow default, so that dispatch stays fail closed.

use crate::{
    instance::Backend,
    model::{BackendPolicy, WorkflowDefaults},
};
use serde_json::{Map, Value};

/// The workflow-level default backend, when authored as a non-empty string.
#[must_use]
pub fn default_backend(defaults: &WorkflowDefaults) -> Option<&str> {
    defaults
        .attributes
        .get("backend")
        .and_then(Value::as_str)
        .filter(|backend| !backend.is_empty())
}

/// Effective node type of a resolved registry payload.
///
/// An explicit string wins. A missing or null `nodeType` means `agent` when a
/// backend is resolvable. Any other value, or no resolvable backend, is `None`.
#[must_use]
pub fn payload_node_type<'a>(payload: &'a Value, default_backend: Option<&str>) -> Option<&'a str> {
    let object = payload.as_object()?;
    match object.get("nodeType") {
        Some(value) if !value.is_null() => value.as_str(),
        _ if object.get("executionBackend").is_some_and(Value::is_string) => Some("agent"),
        _ if ["executionBackend", "command", "container", "sleep"]
            .iter()
            .any(|key| object.get(*key).is_some_and(|value| !value.is_null())) =>
        {
            None
        }
        _ => match object.get("backendPolicy").filter(|value| !value.is_null()) {
            // A declared policy is authoritative, as in Riela: the workflow
            // default never stands in for a policy that resolves to nothing.
            Some(_) => policy_backend(object).is_some().then_some("agent"),
            None => default_backend.is_some().then_some("agent"),
        },
    }
}

/// The backend and policy selected by a payload's valid `backendPolicy`.
///
/// Preferred backends come first in authored order, then the remaining allowed
/// ones. The Cursor SDK backend is skipped because no local executor provides it.
fn policy_backend(payload: &Map<String, Value>) -> Option<(Backend, BackendPolicy)> {
    let value = payload.get("backendPolicy")?;
    let policy = serde_json::from_value::<BackendPolicy>(value.clone()).ok()?;
    if !policy.valid(false, payload.get("model").and_then(Value::as_str)) {
        return None;
    }
    let selected = policy
        .preferred
        .iter()
        .chain(
            policy
                .allowed
                .iter()
                .filter(|backend| !policy.preferred.contains(backend)),
        )
        .find(|backend| **backend != Backend::Cursor)?;
    let selected = selected.clone();
    Some((selected, policy))
}

/// Pin the backend of an agent payload that does not author `executionBackend`.
///
/// A declared backend policy takes the place of the workflow default. A payload
/// that already pins a backend, or for which nothing resolves, is left unchanged.
pub fn pin_backend(payload: &mut Map<String, Value>, default_backend: Option<&str>) {
    if payload
        .get("executionBackend")
        .is_some_and(|value| !value.is_null())
    {
        return;
    }
    if payload
        .get("backendPolicy")
        .is_some_and(|value| !value.is_null())
    {
        let Some((selected, policy)) = policy_backend(payload) else {
            return;
        };
        let Ok(backend) = serde_json::to_value(&selected) else {
            return;
        };
        if let Some(model) = policy.model_by_backend.get(&selected) {
            payload.insert("model".into(), Value::String(model.clone()));
        }
        payload.insert("executionBackend".into(), backend);
        payload.remove("backendPolicy");
    } else if let Some(backend) = default_backend {
        payload.insert("executionBackend".into(), Value::String(backend.to_owned()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn missing_node_type_is_agent_only_with_a_resolvable_backend() {
        for (payload, default, expected) in [
            (
                json!({"executionBackend":"codex-agent"}),
                None,
                Some("agent"),
            ),
            (
                json!({"nodeType":null,"executionBackend":"codex-agent"}),
                None,
                Some("agent"),
            ),
            (
                json!({"backendPolicy":{"allowed":["codex-agent"],"preferred":[],"modelByBackend":[]}}),
                None,
                Some("agent"),
            ),
            (json!({"prompt":"p"}), Some("codex-agent"), Some("agent")),
            (json!({"prompt":"p","model":"m"}), None, None),
            (json!({"backendPolicy":{"allowed":[]}}), None, None),
            (
                json!({"backendPolicy":{"allowed":["official/cursor-sdk"]}}),
                None,
                None,
            ),
            (json!({"backendPolicy":{"allowed":["unknown"]}}), None, None),
            (json!({"command":{}}), Some("codex-agent"), None),
            (json!({"nodeType":"command"}), None, Some("command")),
            (
                json!({"nodeType":3,"executionBackend":"codex-agent"}),
                None,
                None,
            ),
            (json!({"executionBackend":3}), Some("codex-agent"), None),
        ] {
            assert_eq!(payload_node_type(&payload, default), expected, "{payload}");
        }
    }

    #[test]
    fn pin_prefers_policy_then_default() {
        let mut payload = json!({"backendPolicy":{
            "allowed":["claude-code-agent","codex-agent"],
            "preferred":["official/cursor-sdk","codex-agent"],
            "modelByBackend":[]
        }});
        payload["backendPolicy"]["allowed"]
            .as_array_mut()
            .unwrap()
            .push(json!("official/cursor-sdk"));
        payload["backendPolicy"]["modelByBackend"] = json!(["codex-agent", "model-c"]);
        let payload_map = payload.as_object_mut().unwrap();
        pin_backend(payload_map, Some("claude-code-agent"));
        assert_eq!(payload_map["executionBackend"], "codex-agent");
        assert_eq!(payload_map["model"], "model-c");
        assert!(!payload_map.contains_key("backendPolicy"));

        let mut plain = Map::new();
        pin_backend(&mut plain, Some("claude-code-agent"));
        assert_eq!(plain["executionBackend"], "claude-code-agent");
        let mut none = Map::new();
        pin_backend(&mut none, None);
        assert!(none.is_empty());
    }

    #[test]
    fn node_type_and_pin_agree_when_the_policy_resolves_to_nothing() {
        let policy = |allowed: Value| json!({"backendPolicy":{"allowed":allowed,"preferred":[],"modelByBackend":[]}});
        for payload in [
            policy(json!(["official/cursor-sdk"])),
            policy(json!(["unknown"])),
            policy(json!([])),
            json!({"backendPolicy":{"allowed":["codex-agent"]}}),
            json!({"backendPolicy":"codex-agent"}),
        ] {
            assert_eq!(
                payload_node_type(&payload, Some("codex-agent")),
                None,
                "{payload}"
            );
            let mut pinned = payload.as_object().unwrap().clone();
            pin_backend(&mut pinned, Some("codex-agent"));
            assert!(!pinned.contains_key("executionBackend"), "{payload}");
        }
        for payload in [
            json!({"backendPolicy":null}),
            policy(json!(["claude-code-agent"])),
        ] {
            assert_eq!(
                payload_node_type(&payload, Some("codex-agent")),
                Some("agent")
            );
            let mut pinned = payload.as_object().unwrap().clone();
            pin_backend(&mut pinned, Some("codex-agent"));
            assert!(pinned["executionBackend"].is_string(), "{payload}");
        }
    }
}
