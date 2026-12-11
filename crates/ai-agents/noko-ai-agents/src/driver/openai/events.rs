//! Vendor stream event parsing and token usage normalization.
//!
//! Every vendor is normalized to the same meaning: `input_tokens` is the whole
//! prompt including cached tokens, `cached_input_tokens` is the part of it read
//! from a cache, `output_tokens` is all generated tokens including reasoning,
//! `reasoning_output_tokens` is the reasoning part, and `cost_usd` is present
//! only when the vendor reports a cost.
use super::common::HttpVendor;
use crate::core::{AgentEvent, Usage};
use serde_json::Value;

fn canonical_stop(vendor: HttpVendor, value: &str) -> Option<&'static str> {
    match (vendor, value) {
        (HttpVendor::OpenAi, "completed")
        | (HttpVendor::Anthropic, "end_turn" | "stop_sequence" | "tool_use")
        | (HttpVendor::Gemini, "STOP")
        | (HttpVendor::OpenRouter, "stop" | "tool_calls") => Some("end_turn"),
        (HttpVendor::OpenAi, "incomplete")
        | (HttpVendor::Anthropic, "max_tokens")
        | (HttpVendor::Gemini, "MAX_TOKENS")
        | (HttpVendor::OpenRouter, "length") => Some("max_tokens"),
        (HttpVendor::Anthropic, "refusal")
        | (
            HttpVendor::Gemini,
            "SAFETY" | "RECITATION" | "PROHIBITED_CONTENT" | "BLOCKLIST" | "SPII",
        )
        | (HttpVendor::OpenRouter, "content_filter") => Some("refusal"),
        _ => None,
    }
}
pub(super) fn parse_event(
    vendor: HttpVendor,
    v: &Value,
    text: &mut String,
    id: &mut Option<String>,
    usage: &mut Option<Usage>,
    stop: &mut String,
    events: &mut Vec<AgentEvent>,
) {
    let kind = v["type"].as_str().unwrap_or("");
    let mut delta = None;
    let mut thinking = None;
    match vendor {
        HttpVendor::OpenAi => {
            if let Some(s) = v.pointer("/response/id").and_then(Value::as_str) {
                *id = Some(s.into());
            }
            if kind == "response.output_text.delta" {
                delta = v["delta"].as_str();
            }
            if kind.contains("reasoning") && kind.ends_with(".delta") {
                thinking = v["delta"].as_str();
            }
            if let Some(reason) = v
                .pointer("/response/status")
                .and_then(Value::as_str)
                .and_then(|s| canonical_stop(vendor, s))
            {
                *stop = reason.into();
            }
        }
        HttpVendor::Anthropic => {
            if let Some(s) = v.pointer("/message/id").and_then(Value::as_str) {
                *id = Some(s.into());
            }
            match v.pointer("/delta/type").and_then(Value::as_str) {
                Some("text_delta") => delta = v.pointer("/delta/text").and_then(Value::as_str),
                Some("thinking_delta") => {
                    thinking = v.pointer("/delta/thinking").and_then(Value::as_str)
                }
                _ => {}
            }
            if let Some(reason) = v
                .pointer("/delta/stop_reason")
                .and_then(Value::as_str)
                .and_then(|s| canonical_stop(vendor, s))
            {
                *stop = reason.into();
            }
        }
        HttpVendor::Gemini => {
            if let Some(parts) = v
                .pointer("/candidates/0/content/parts")
                .and_then(Value::as_array)
            {
                for part in parts {
                    if let Some(s) = part["text"].as_str() {
                        if part["thought"].as_bool() == Some(true) {
                            events.push(AgentEvent::ThinkingDelta(s.into()));
                        } else {
                            text.push_str(s);
                            events.push(AgentEvent::TextDelta(s.into()));
                        }
                    }
                }
            }
            if let Some(reason) = v
                .pointer("/candidates/0/finishReason")
                .and_then(Value::as_str)
                .and_then(|s| canonical_stop(vendor, s))
            {
                *stop = reason.into();
            }
        }
        HttpVendor::OpenRouter => {
            delta = v
                .pointer("/choices/0/delta/content")
                .and_then(Value::as_str);
            thinking = v
                .pointer("/choices/0/delta/reasoning")
                .and_then(Value::as_str);
            if let Some(reason) = v
                .pointer("/choices/0/finish_reason")
                .and_then(Value::as_str)
                .and_then(|s| canonical_stop(vendor, s))
            {
                *stop = reason.into();
            }
        }
        HttpVendor::CursorApi => {}
    }
    if let Some(s) = delta {
        text.push_str(s);
        events.push(AgentEvent::TextDelta(s.into()));
    }
    if let Some(s) = thinking {
        events.push(AgentEvent::ThinkingDelta(s.into()));
    }
    let u = match vendor {
        HttpVendor::OpenAi => v.pointer("/response/usage").or_else(|| v.get("usage")),
        HttpVendor::Anthropic => v.get("usage").or_else(|| v.pointer("/message/usage")),
        HttpVendor::Gemini => v.get("usageMetadata"),
        HttpVendor::OpenRouter => v.get("usage"),
        HttpVendor::CursorApi => None,
    };
    if let Some(u) = u.filter(|u| u.is_object()) {
        let mut next = usage.clone().unwrap_or_default();
        merge_usage(vendor, u, &mut next);
        events.push(AgentEvent::Usage(next.clone()));
        *usage = Some(next);
    }
}

/// Fold one vendor usage object into the normalized record. Fields absent from
/// this object keep their earlier values.
fn merge_usage(vendor: HttpVendor, u: &Value, next: &mut Usage) {
    let count = |pointer: &str| u.pointer(pointer).and_then(Value::as_u64);
    let (input, cached, output, reasoning) = match vendor {
        HttpVendor::OpenAi => (
            count("/input_tokens"),
            count("/input_tokens_details/cached_tokens"),
            count("/output_tokens"),
            count("/output_tokens_details/reasoning_tokens"),
        ),
        HttpVendor::Anthropic => {
            // `input_tokens` excludes cache reads and writes on this API. A
            // later delta may omit the cache fields, so never shrink the total.
            let read = count("/cache_read_input_tokens");
            let input = count("/input_tokens").map(|fresh| {
                fresh
                    .saturating_add(read.unwrap_or(0))
                    .saturating_add(count("/cache_creation_input_tokens").unwrap_or(0))
                    .max(next.input_tokens.unwrap_or(0))
            });
            (
                input,
                read,
                count("/output_tokens"),
                count("/output_tokens_details/thinking_tokens"),
            )
        }
        HttpVendor::Gemini => {
            // `candidatesTokenCount` excludes thought tokens on this API.
            let candidates = count("/candidatesTokenCount");
            let thoughts = count("/thoughtsTokenCount");
            let output = (candidates.is_some() || thoughts.is_some()).then(|| {
                candidates.unwrap_or(0).saturating_add(
                    thoughts
                        .or(next.reasoning_output_tokens)
                        .unwrap_or_default(),
                )
            });
            (
                count("/promptTokenCount"),
                count("/cachedContentTokenCount"),
                output,
                thoughts,
            )
        }
        HttpVendor::OpenRouter => {
            next.cost_usd = u["cost"]
                .as_f64()
                .filter(|cost| cost.is_finite() && *cost >= 0.0)
                .or(next.cost_usd);
            (
                count("/prompt_tokens"),
                count("/prompt_tokens_details/cached_tokens"),
                count("/completion_tokens"),
                count("/completion_tokens_details/reasoning_tokens"),
            )
        }
        HttpVendor::CursorApi => (None, None, None, None),
    };
    next.input_tokens = input.or(next.input_tokens);
    next.cached_input_tokens = cached.or(next.cached_input_tokens);
    next.output_tokens = output.or(next.output_tokens);
    next.reasoning_output_tokens = reasoning.or(next.reasoning_output_tokens);
    // OpenAI and OpenRouter spell it total_tokens, Gemini totalTokenCount.
    // Anthropic reports none.
    next.total_tokens = count("/total_tokens")
        .or_else(|| count("/totalTokenCount"))
        .or(next.total_tokens);
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn parse(vendor: HttpVendor, values: &[Value]) -> Usage {
        let (mut text, mut id, mut usage) = (String::new(), None, None);
        let (mut stop, mut events) = (String::new(), Vec::new());
        for value in values {
            parse_event(
                vendor,
                value,
                &mut text,
                &mut id,
                &mut usage,
                &mut stop,
                &mut events,
            );
        }
        usage.unwrap()
    }

    fn expected(input: u64, cached: u64, output: u64, reasoning: u64) -> Usage {
        Usage {
            input_tokens: Some(input),
            cached_input_tokens: Some(cached),
            output_tokens: Some(output),
            reasoning_output_tokens: Some(reasoning),
            ..Usage::default()
        }
    }

    #[test]
    fn anthropic_input_includes_cache_reads_and_writes() {
        let usage = parse(
            HttpVendor::Anthropic,
            &[
                json!({"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":5,"output_tokens":1}}}),
                json!({"type":"message_delta","usage":{"input_tokens":10,"output_tokens":7,"output_tokens_details":{"thinking_tokens":3}}}),
            ],
        );
        assert_eq!(usage, expected(35, 20, 7, 3));
    }

    #[test]
    fn gemini_output_includes_thought_tokens() {
        let usage = parse(
            HttpVendor::Gemini,
            &[
                json!({"usageMetadata":{"promptTokenCount":30,"cachedContentTokenCount":8,"candidatesTokenCount":5,"thoughtsTokenCount":4}}),
                json!({"usageMetadata":{"candidatesTokenCount":6}}),
            ],
        );
        assert_eq!(usage, expected(30, 8, 10, 4));
    }

    #[test]
    fn openrouter_reports_cached_reasoning_and_cost() {
        let usage = parse(
            HttpVendor::OpenRouter,
            &[
                json!({"usage":{"prompt_tokens":12,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":2},"completion_tokens_details":{"reasoning_tokens":4},"cost":0.25}}),
            ],
        );
        assert_eq!(
            usage,
            Usage {
                cost_usd: Some(0.25),
                ..expected(12, 2, 9, 4)
            }
        );
    }

    #[test]
    fn openai_reports_cached_and_reasoning_details() {
        let usage = parse(
            HttpVendor::OpenAi,
            &[
                json!({"response":{"usage":{"input_tokens":11,"output_tokens":6,"input_tokens_details":{"cached_tokens":3},"output_tokens_details":{"reasoning_tokens":2}}}}),
            ],
        );
        assert_eq!(usage, expected(11, 3, 6, 2));
    }
}
