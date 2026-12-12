use std::sync::Arc;

use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    core::{
        ChildEnvironment, PermissionDecision, PermissionOption, PermissionOptionKind,
        PermissionPrompt,
    },
    executor::ClientHandle,
};

/// Check an OpenCode model against the default and the host's model grant.
#[must_use]
pub fn model_admitted(model: &str, default: Option<&str>, allowed: Option<&str>) -> bool {
    !model.trim().is_empty() && (Some(model) == default || Some(model) == allowed)
}

/// Determine whether an offered permission option can be forwarded to the host.
#[must_use]
pub fn permission_option_allowed(kind: &str) -> bool {
    matches!(kind, "allow_once" | "reject_once" | "reject_always")
}

/// Build the only configuration and credential environment passed to OpenCode.
pub(super) fn environment(
    model: Option<&str>,
    default_model: Option<&str>,
    supplied: &ChildEnvironment,
) -> ChildEnvironment {
    let mut config = json!({"autoupdate": false, "share": "disabled", "permission": {"*": "ask", "edit": "ask", "bash": "ask", "webfetch": "ask"}});
    if let Some(model) = model.or(default_model) {
        config["small_model"] = json!(model);
    }
    if let Some(model) = model.filter(|model| Some(*model) != default_model) {
        config["model"] = json!(model);
    }
    config.sort_all_objects();
    let mut env = ChildEnvironment::new();
    env.insert("OPENCODE_CONFIG_CONTENT", config.to_string());
    for (key, value) in supplied.iter_exposed() {
        if key == "OPENROUTER_API_KEY" {
            env.insert(key, value);
        }
    }
    env
}

fn permission_prompt(params: &Value, tool_kind_allowed: bool) -> Option<PermissionPrompt> {
    let tool = params.get("toolCall")?;
    tool.get("kind").and_then(Value::as_str)?;
    if !tool_kind_allowed {
        return None;
    }
    let (Some(id), Some(title), Some(options)) = (
        tool.get("toolCallId").and_then(Value::as_str),
        tool.get("title").and_then(Value::as_str),
        params.get("options").and_then(Value::as_array),
    ) else {
        return None;
    };
    let options: Vec<PermissionOption> = options
        .iter()
        .filter_map(|value| {
            let option_kind = value.get("kind")?.as_str()?;
            if !permission_option_allowed(option_kind) {
                return None;
            }
            let kind = match option_kind {
                "allow_once" => PermissionOptionKind::AllowOnce,
                "reject_once" => PermissionOptionKind::RejectOnce,
                "reject_always" => PermissionOptionKind::RejectAlways,
                _ => return None,
            };
            Some(PermissionOption {
                id: value.get("optionId")?.as_str()?.to_owned(),
                name: value.get("name")?.as_str()?.to_owned(),
                kind,
            })
        })
        .collect();
    Some(PermissionPrompt {
        tool_call_id: id.to_owned(),
        title: title.to_owned(),
        kind: tool.get("kind").and_then(Value::as_str).map(str::to_owned),
        options,
        raw_input: tool.get("rawInput").cloned(),
    })
}

/// Resolve a host selection against the permission options actually offered.
#[must_use]
pub fn permission_outcome(
    params: &Value,
    tool_kind_allowed: bool,
    selected: Option<&str>,
) -> Value {
    if let (Some(prompt), Some(id)) = (permission_prompt(params, tool_kind_allowed), selected)
        && prompt.options.iter().any(|option| option.id == id)
    {
        return json!({"outcome": {"outcome": "selected", "optionId": id}});
    }
    json!({"outcome": {"outcome": "cancelled"}})
}

pub(super) async fn permission(
    client: &Arc<dyn ClientHandle>,
    params: Value,
    cancel: CancellationToken,
) -> Value {
    let allowed = params
        .get("toolCall")
        .and_then(|tool| tool.get("kind"))
        .and_then(Value::as_str)
        .is_some_and(|kind| client.allows_tool_kind(kind));
    let Some(prompt) = permission_prompt(&params, allowed) else {
        return permission_outcome(&params, allowed, None);
    };
    let decision = client.request_permission(cancel, prompt).await;
    let selected = match &decision {
        PermissionDecision::Selected(id) => Some(id.as_str()),
        _ => None,
    };
    permission_outcome(&params, allowed, selected)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn configuration_keys_are_sorted() {
        let env = environment(Some("m"), Some("d"), &ChildEnvironment::new());
        assert_eq!(
            env.iter_exposed().collect::<Vec<_>>(),
            [(
                "OPENCODE_CONFIG_CONTENT",
                r#"{"autoupdate":false,"model":"m","permission":{"*":"ask","bash":"ask","edit":"ask","webfetch":"ask"},"share":"disabled","small_model":"m"}"#
            )]
        );
    }
}
