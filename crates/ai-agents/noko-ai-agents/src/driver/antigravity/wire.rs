//! Decoding of `agy --output-format stream-json` records.
//!
//! `agy` nests each payload under the event name, for example
//! `{"event":"step_update","step_update":{...}}`. Records that carry the same
//! fields at the top level are accepted too.

use crate::{
    core::{AgentEvent, Usage},
    driver::cliturn::ParsedLine,
};
use serde_json::Value;

/// Decode one stream record.
pub(super) fn parse(value: &Value) -> ParsedLine {
    let kind = string(value, &["event", "type"]).unwrap_or("");
    let body = value
        .get(kind)
        .filter(|body| body.is_object() && matches!(kind, "step_update" | "result"))
        .unwrap_or(value);
    let mut parsed = ParsedLine {
        vendor_session_id: string(body, &["conversation_id"])
            .or_else(|| string(value, &["conversation_id"]))
            .map(str::to_owned),
        ..Default::default()
    };
    match kind {
        "step_update" => step_update(body, &mut parsed),
        "result" => result(body, &mut parsed),
        _ => {}
    }
    if let Some(usage) = body
        .get("usage")
        .or_else(|| value.get("usage"))
        .filter(|usage| usage.is_object())
    {
        let count = |name: &str| usage.get(name).and_then(Value::as_u64);
        // The total is the vendor's own figure and is never derived.
        let usage = Usage {
            input_tokens: count("input_tokens"),
            output_tokens: count("output_tokens"),
            total_tokens: count("total_tokens"),
            ..Default::default()
        };
        parsed.events.push(AgentEvent::Usage(usage.clone()));
        parsed.usage = Some(usage);
    }
    parsed
}

/// The first of `names` that holds a string.
fn string<'a>(value: &'a Value, names: &[&str]) -> Option<&'a str> {
    names
        .iter()
        .find_map(|name| value.get(name).and_then(Value::as_str))
}

fn step_update(step: &Value, parsed: &mut ParsedLine) {
    let step_type = string(step, &["step_type"]);
    if step_type == Some("agent_response")
        && let Some(text) = string(step, &["text_delta"]).filter(|text| !text.is_empty())
    {
        parsed.events.push(AgentEvent::TextDelta(text.into()));
    }
    // The first non-empty of the two spellings, not the first present one.
    if let Some(text) = ["thinking_delta", "thought_delta"]
        .iter()
        .filter_map(|name| string(step, &[name]))
        .find(|text| !text.is_empty())
    {
        parsed.events.push(AgentEvent::ThinkingDelta(text.into()));
    }
    if step_type == Some("tool") {
        parsed.events.push(tool_call(step));
    }
}

fn tool_call(step: &Value) -> AgentEvent {
    let info = &step["tool_info"];
    let params = &info["parameters"];
    let path = string(params, &["Path", "path"]);
    let command = string(params, &["CommandLine", "command"]);
    let id = string(step, &["tool_call_id"]).map_or_else(
        || {
            let index = step
                .get("step_index")
                .or_else(|| step.get("index"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            format!("step-{index}")
        },
        str::to_owned,
    );
    let state = string(step, &["state", "status"])
        .unwrap_or("")
        .to_ascii_uppercase();
    let status = match state.as_str() {
        "DONE" | "COMPLETED" => "completed",
        "ERROR" | "FAILED" => "failed",
        "ACTIVE" | "RUNNING" => "in_progress",
        _ => "pending",
    };
    let name = string(step, &["tool_name"])
        .or_else(|| string(info, &["name"]))
        .unwrap_or("tool");
    AgentEvent::ToolCall {
        id,
        title: path.or(command).unwrap_or(name).into(),
        kind: Some(tool_kind(name).into()),
        status: Some(status.into()),
        location: path.map(str::to_owned),
        input: info.get("parameters").cloned(),
        output: info.get("output").cloned(),
    }
}

/// Known `agy` tool names first, then a match on the kind word in the name.
fn tool_kind(name: &str) -> &'static str {
    match name {
        "read_file" | "view_file" | "view_file_outline" | "view_code_item" => "read",
        "write_file"
        | "write_to_file"
        | "edit_file"
        | "replace_file_content"
        | "multi_replace_file_content"
        | "sed_file"
        | "notebook_edit" => "edit",
        "run_command" | "send_command_input" | "command_status" => "execute",
        "grep_search" | "find_by_name" | "list_dir" => "search",
        "search_web" | "read_url_content" | "open_browser_url" | "read_browser_page" => "fetch",
        _ => {
            let lower = name.to_ascii_lowercase();
            ["read", "edit", "execute", "search", "fetch"]
                .into_iter()
                .find(|kind| lower.contains(kind))
                .unwrap_or("other")
        }
    }
}

fn result(result: &Value, parsed: &mut ParsedLine) {
    // A failed result's text is never an answer.
    if string(result, &["status"]) == Some("ERROR") {
        return;
    }
    // An empty snapshot must not erase the accumulated response.
    if let Some(text) =
        string(result, &["response", "result", "text"]).filter(|text| !text.is_empty())
    {
        parsed.result_text = Some(text.into());
        parsed
            .events
            .push(AgentEvent::ResponseSnapshot(text.into()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_tool_names_win_over_the_substring_fallback() {
        for (name, kind) in [
            ("view_file", "read"),
            ("write_to_file", "edit"),
            ("run_command", "execute"),
            ("list_dir", "search"),
            ("read_url_content", "fetch"),
            ("read_browser_page", "fetch"),
            ("custom_search", "search"),
            ("unknown", "other"),
        ] {
            assert_eq!(tool_kind(name), kind, "{name}");
        }
    }
}
