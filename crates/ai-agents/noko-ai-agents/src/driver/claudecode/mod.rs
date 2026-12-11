//! Claude Code CLI driver.
use crate::{
    core::{AgentError, AgentEvent, PlanEntry, SessionConfig, TurnInput, Usage, Vendor},
    driver::{
        cliturn::{CliTurnSession, CliTurnSpec, ParsedLine, prompt_text, request},
        proc::ProcessRequest,
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
    routing::{claude_code_environment, claude_mcp_config_args, resolve_implicit_provider},
};
use noko_redact::Redactor;
use serde_json::Value;
use std::sync::Arc;

/// Claude Code CLI executor.
#[derive(Default)]
pub struct ClaudeCodeDriver;
struct ClaudeSpec;
impl Executor for ClaudeCodeDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            request(&config, Vendor::ClaudeCode, Vec::new(), None)?;
            Ok(Box::new(CliTurnSession::new(config, Arc::new(ClaudeSpec))) as Box<dyn Session>)
        })
    }
}
impl CliTurnSpec for ClaudeSpec {
    fn build(
        &self,
        config: &SessionConfig,
        input: &TurnInput,
        id: Option<&str>,
    ) -> Result<(ProcessRequest, Redactor), AgentError> {
        let mut args = vec![
            "-p".into(),
            "--output-format".into(),
            "stream-json".into(),
            "--include-partial-messages".into(),
            "--verbose".into(),
        ];
        if let Some(id) = id {
            args.extend(["--resume".into(), id.into()]);
        }
        let selected_model = input.model_override.as_deref().or(config.model.as_deref());
        let provider = resolve_implicit_provider(
            Vendor::ClaudeCode,
            config.provider_name.as_deref(),
            config.base_url.as_deref(),
            selected_model,
            config.api_key_env.as_deref(),
        )
        .map_err(|e| AgentError::InvalidParams(e.to_string()))?;
        let model = provider
            .as_ref()
            .and_then(|(_, model)| model.as_deref())
            .or(selected_model);
        if let Some(model) = model {
            args.extend(["--model".into(), model.into()]);
        }
        let servers = crate::routing::validate_mcp_servers(
            crate::routing::AcpMcpMode::V1,
            Vendor::ClaudeCode,
            &config.mcp_servers,
        )?;
        args.extend(config.arguments.clone());
        if let Some(preset) = config.tool_policy_preset {
            args.extend(crate::policy::claude_preset_arguments(
                preset,
                !config.mcp_servers.is_empty(),
            ));
        }
        if !servers.is_empty()
            && (config.tool_policy_preset.is_none()
                || config.tool_policy_preset == Some(crate::core::ToolPolicyPreset::NoTools))
        {
            args.extend(claude_mcp_config_args(&servers)?);
        }
        let mut req = request(
            config,
            Vendor::ClaudeCode,
            args,
            Some(prompt_text(config, input).into_bytes()),
        )?;
        let mut redactor = Redactor::new();
        if let Some((provider, _)) = provider {
            let env = claude_code_environment(&provider, &config.env)
                .map_err(|e| AgentError::InvalidParams(e.to_string()))?;
            for (key, value) in env.iter_exposed() {
                redactor.register_secret(value);
                req.extra_env.insert(key, value);
            }
        }
        for server in &servers {
            for (_, value) in server.env.iter_exposed() {
                redactor.register_secret(value);
            }
        }
        for (_, value) in req.extra_env.iter_exposed() {
            redactor.register_secret(value);
        }
        Ok((req, redactor))
    }
    fn parse(&self, value: &Value) -> ParsedLine {
        let mut parsed = ParsedLine {
            vendor_session_id: value
                .get("session_id")
                .and_then(Value::as_str)
                .map(str::to_owned),
            ..Default::default()
        };
        match value.get("type").and_then(Value::as_str).unwrap_or("") {
            "stream_event" => {
                let delta = &value["event"]["delta"];
                if let Some(text) = delta.get("text").and_then(Value::as_str) {
                    parsed.events.push(AgentEvent::TextDelta(text.into()));
                }
                if let Some(text) = delta.get("thinking").and_then(Value::as_str) {
                    parsed.events.push(AgentEvent::ThinkingDelta(text.into()));
                }
            }
            "assistant" | "user" => {
                if value["type"] == "assistant"
                    && value.get("parent_tool_use_id").is_none_or(Value::is_null)
                {
                    let u = &value["message"]["usage"];
                    if let Some(input) = u.get("input_tokens").and_then(Value::as_u64) {
                        let used = input
                            .saturating_add(
                                u.get("cache_read_input_tokens")
                                    .and_then(Value::as_u64)
                                    .unwrap_or(0),
                            )
                            .saturating_add(
                                u.get("cache_creation_input_tokens")
                                    .and_then(Value::as_u64)
                                    .unwrap_or(0),
                            );
                        let usage = Usage {
                            context_used: Some(used),
                            ..Default::default()
                        };
                        parsed.events.push(AgentEvent::Usage(usage.clone()));
                        parsed.usage = Some(usage);
                    }
                }
                if let Some(content) = value["message"]["content"].as_array() {
                    for item in content {
                        if item.get("type").and_then(Value::as_str) == Some("tool_use") {
                            let name = item.get("name").and_then(Value::as_str).unwrap_or("tool");
                            if name == "TodoWrite" {
                                if let Some(todos) = item["input"]["todos"].as_array() {
                                    parsed.events.push(AgentEvent::Plan(
                                        todos
                                            .iter()
                                            .map(|todo| PlanEntry {
                                                content: todo["content"]
                                                    .as_str()
                                                    .unwrap_or("")
                                                    .into(),
                                                priority: todo["priority"]
                                                    .as_str()
                                                    .unwrap_or("medium")
                                                    .into(),
                                                status: todo["status"]
                                                    .as_str()
                                                    .unwrap_or("pending")
                                                    .into(),
                                            })
                                            .collect(),
                                    ));
                                }
                            } else {
                                parsed.events.push(AgentEvent::ToolCall {
                                    id: item["id"].as_str().unwrap_or("").into(),
                                    title: name.chars().take(120).collect(),
                                    kind: Some(name.into()),
                                    status: Some("in_progress".into()),
                                    location: None,
                                    input: item.get("input").cloned(),
                                    output: None,
                                });
                            }
                        } else if item.get("type").and_then(Value::as_str) == Some("tool_result") {
                            parsed.events.push(AgentEvent::ToolCall {
                                id: item["tool_use_id"].as_str().unwrap_or("").into(),
                                title: "Tool result".into(),
                                kind: None,
                                status: Some(
                                    if item["is_error"].as_bool().unwrap_or(false) {
                                        "failed"
                                    } else {
                                        "completed"
                                    }
                                    .into(),
                                ),
                                location: None,
                                input: None,
                                output: item.get("content").cloned(),
                            });
                        }
                    }
                }
            }
            "result" => {
                if let Some(text) = value.get("result").and_then(Value::as_str) {
                    parsed.result_text = Some(text.into());
                    parsed
                        .events
                        .push(AgentEvent::ResponseSnapshot(text.into()));
                }
                if let Some(u) = value.get("usage") {
                    // `input_tokens` excludes cache reads and writes; normalize
                    // to the whole prompt.
                    let count = |name: &str| u.get(name).and_then(Value::as_u64);
                    let cache_read = count("cache_read_input_tokens");
                    let input_tokens = count("input_tokens").map(|fresh| {
                        fresh
                            .saturating_add(cache_read.unwrap_or(0))
                            .saturating_add(count("cache_creation_input_tokens").unwrap_or(0))
                    });
                    let usage = Usage {
                        context_window: value
                            .get("modelUsage")
                            .and_then(Value::as_object)
                            .and_then(|m| {
                                m.values()
                                    .find_map(|v| v.get("contextWindow").and_then(Value::as_u64))
                            }),
                        input_tokens,
                        output_tokens: count("output_tokens"),
                        cached_input_tokens: cache_read,
                        cost_usd: value
                            .get("total_cost_usd")
                            .and_then(Value::as_f64)
                            .filter(|cost| cost.is_finite() && *cost >= 0.0),
                        ..Default::default()
                    };
                    parsed.events.push(AgentEvent::Usage(usage.clone()));
                    parsed.usage = Some(usage);
                }
            }
            _ => {}
        }
        parsed
    }
}
