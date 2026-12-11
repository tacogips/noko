//! Synchronous mapping of app-server notifications to agent events.

use std::collections::{HashMap, HashSet};

use serde_json::{Value, json};

use crate::core::{AgentEvent, PlanEntry, Usage};

const MAX_COMMAND_OUTPUT_BYTES: usize = 64 * 1024;

/// Observes notifications in arrival order before asynchronous request handling.
#[derive(Default)]
pub(super) struct Mapper {
    items: HashMap<String, Value>,
    reasoning_with_deltas: HashSet<String>,
    command_output: HashMap<String, String>,
}

impl Mapper {
    pub(super) fn reset_turn(&mut self) {
        self.items.clear();
        self.reasoning_with_deltas.clear();
        self.command_output.clear();
    }

    pub(super) fn observe(&mut self, method: &str, params: &Value) -> Vec<AgentEvent> {
        let id = params.get("itemId").and_then(Value::as_str).unwrap_or("");
        match method {
            "item/agentMessage/delta" => text_delta(params)
                .map(AgentEvent::TextDelta)
                .into_iter()
                .collect(),
            "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
                if let Some(delta) = text_delta(params) {
                    self.reasoning_with_deltas.insert(id.to_owned());
                    vec![AgentEvent::ThinkingDelta(delta)]
                } else {
                    Vec::new()
                }
            }
            "item/commandExecution/outputDelta" => {
                let Some(delta) = params.get("delta").and_then(Value::as_str) else {
                    return Vec::new();
                };
                let output = self.command_output.entry(id.to_owned()).or_default();
                let remaining = MAX_COMMAND_OUTPUT_BYTES.saturating_sub(output.len());
                let mut end = remaining.min(delta.len());
                while !delta.is_char_boundary(end) {
                    end -= 1;
                }
                output.push_str(&delta[..end]);
                if end == 0 {
                    return Vec::new();
                }
                self.items
                    .get(id)
                    .and_then(|item| tool_event(item, Some(output.clone()), false))
                    .into_iter()
                    .collect()
            }
            "item/started" | "item/completed" => {
                let Some(item) = params.get("item").filter(|item| item.is_object()) else {
                    return Vec::new();
                };
                let Some(id) = item.get("id").and_then(Value::as_str) else {
                    return Vec::new();
                };
                self.items.insert(id.to_owned(), item.clone());
                let completed = method == "item/completed";
                match item.get("type").and_then(Value::as_str).unwrap_or("") {
                    "agentMessage" if completed => item
                        .get("text")
                        .and_then(Value::as_str)
                        .map(|text| AgentEvent::ResponseSnapshot(text.to_owned()))
                        .into_iter()
                        .collect(),
                    "reasoning" if completed && !self.reasoning_with_deltas.contains(id) => {
                        reasoning_snapshot(item)
                            .map(AgentEvent::ThinkingDelta)
                            .into_iter()
                            .collect()
                    }
                    "commandExecution" | "fileChange" | "mcpToolCall" | "webSearch" => {
                        let output = self.command_output.get(id).cloned();
                        tool_event(item, output, completed).into_iter().collect()
                    }
                    _ => Vec::new(),
                }
            }
            "turn/plan/updated" => {
                let Some(entries) = params.get("plan").and_then(Value::as_array) else {
                    return Vec::new();
                };
                vec![AgentEvent::Plan(
                    entries
                        .iter()
                        .filter_map(|entry| {
                            Some(PlanEntry {
                                content: entry.get("step")?.as_str()?.to_owned(),
                                priority: "medium".into(),
                                status: entry
                                    .get("status")
                                    .and_then(Value::as_str)
                                    .unwrap_or("pending")
                                    .to_owned(),
                            })
                        })
                        .collect(),
                )]
            }
            "thread/tokenUsage/updated" => {
                let usage = &params["tokenUsage"]["total"];
                vec![AgentEvent::Usage(Usage {
                    input_tokens: usage.get("inputTokens").and_then(Value::as_u64),
                    output_tokens: usage.get("outputTokens").and_then(Value::as_u64),
                    cached_input_tokens: usage.get("cachedInputTokens").and_then(Value::as_u64),
                    total_tokens: usage.get("totalTokens").and_then(Value::as_u64),
                    reasoning_output_tokens: usage
                        .get("reasoningOutputTokens")
                        .and_then(Value::as_u64),
                    context_window: params
                        .pointer("/tokenUsage/modelContextWindow")
                        .and_then(Value::as_u64),
                    ..Default::default()
                })]
            }
            _ => Vec::new(),
        }
    }
}

fn text_delta(params: &Value) -> Option<String> {
    params
        .get("delta")
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn reasoning_snapshot(item: &Value) -> Option<String> {
    let parts = item
        .get("summary")
        .or_else(|| item.get("content"))?
        .as_array()?;
    let text = parts
        .iter()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>()
        .join("\n");
    (!text.is_empty()).then_some(text)
}

fn tool_event(item: &Value, output: Option<String>, completed: bool) -> Option<AgentEvent> {
    let id = item.get("id")?.as_str()?.to_owned();
    let item_type = item.get("type")?.as_str()?;
    let title = item
        .get("command")
        .or_else(|| item.get("query"))
        .or_else(|| item.get("tool"))
        .and_then(Value::as_str)
        .unwrap_or(item_type)
        .to_owned();
    let state = item.get("status").and_then(Value::as_str).unwrap_or("");
    let status = if matches!(state, "failed" | "declined") {
        "failed"
    } else if completed {
        "completed"
    } else {
        "in_progress"
    };
    let raw_output = output
        .map(Value::String)
        .or_else(|| item.get("result").cloned())
        .or_else(|| item.get("aggregatedOutput").cloned());
    Some(AgentEvent::ToolCall {
        id,
        title,
        kind: Some(
            match item_type {
                "commandExecution" => "execute",
                "fileChange" => "edit",
                "webSearch" => "search",
                _ => "other",
            }
            .into(),
        ),
        status: Some(status.into()),
        location: item.get("path").and_then(Value::as_str).map(str::to_owned),
        input: Some(json!(item)),
        output: raw_output,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_usage_keeps_the_vendor_total() {
        let events = Mapper::default().observe(
            "thread/tokenUsage/updated",
            &json!({"tokenUsage":{"total":{"inputTokens":7,"outputTokens":3,"totalTokens":42}}}),
        );
        let [AgentEvent::Usage(usage)] = events.as_slice() else {
            panic!("expected usage")
        };
        assert_eq!(usage.total_tokens, Some(42));
    }

    #[test]
    fn observes_items_before_deltas_and_caps_command_output() {
        let mut mapper = Mapper::default();
        let item = json!({"id":"c1","type":"commandExecution","command":"test"});
        assert_eq!(
            mapper.observe("item/started", &json!({"item":item})).len(),
            1
        );
        assert!(mapper.items.contains_key("c1"));
        let events = mapper.observe(
            "item/commandExecution/outputDelta",
            &json!({"itemId":"c1", "delta":"x".repeat(MAX_COMMAND_OUTPUT_BYTES + 1)}),
        );
        let AgentEvent::ToolCall {
            output: Some(Value::String(output)),
            ..
        } = &events[0]
        else {
            panic!("expected command output")
        };
        assert_eq!(output.len(), MAX_COMMAND_OUTPUT_BYTES);
        assert!(
            mapper
                .observe(
                    "item/commandExecution/outputDelta",
                    &json!({"itemId":"c1","delta":"more"})
                )
                .is_empty()
        );
        mapper.reset_turn();
        assert!(!mapper.items.contains_key("c1"));
    }

    #[test]
    fn reasoning_snapshots_are_suppressed_after_deltas() {
        let mut mapper = Mapper::default();
        let item = json!({"id":"r1","type":"reasoning","summary":["whole"]});
        assert_eq!(
            mapper.observe(
                "item/reasoning/summaryTextDelta",
                &json!({"itemId":"r1","delta":"part"})
            ),
            vec![AgentEvent::ThinkingDelta("part".into())]
        );
        assert!(
            mapper
                .observe("item/completed", &json!({"item":item}))
                .is_empty()
        );
        mapper.reset_turn();
        assert_eq!(
            mapper.observe("item/completed", &json!({"item":item})),
            vec![AgentEvent::ThinkingDelta("whole".into())]
        );
    }
}
