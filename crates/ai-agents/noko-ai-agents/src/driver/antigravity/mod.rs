//! Antigravity CLI driver.
use crate::{
    core::{AgentError, AgentEvent, SessionConfig, TurnInput, Usage, Vendor},
    driver::{
        cliturn::{CliTurnSession, CliTurnSpec, ParsedLine, prompt_text, request},
        proc::ProcessRequest,
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
};
use noko_redact::Redactor;
use serde_json::Value;
use std::sync::Arc;

/// Antigravity CLI executor.
#[derive(Default)]
pub struct AntigravityDriver;
struct AntigravitySpec;
impl Executor for AntigravityDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            request(&config, Vendor::Antigravity, Vec::new(), None)?;
            if config.tool_policy_preset.is_some() {
                return Err(AgentError::InvalidParams(
                    "tool policy unsupported by Antigravity".into(),
                ));
            }
            Ok(
                Box::new(CliTurnSession::new(config, Arc::new(AntigravitySpec)))
                    as Box<dyn Session>,
            )
        })
    }
}
impl CliTurnSpec for AntigravitySpec {
    fn build(
        &self,
        config: &SessionConfig,
        input: &TurnInput,
        id: Option<&str>,
    ) -> Result<(ProcessRequest, Redactor), AgentError> {
        let mut args = vec!["--output-format".into(), "stream-json".into()];
        if let Some(id) = id {
            args.extend(["--resume".into(), id.into()]);
        }
        if let Some(model) = input.model_override.as_ref().or(config.model.as_ref()) {
            args.extend(["--model".into(), model.clone()]);
        }
        args.extend(config.arguments.clone());
        args.push(format!("-p={}", prompt_text(config, input)));
        let request = request(config, Vendor::Antigravity, args, None)?;
        let mut redactor = Redactor::new();
        for (_, value) in request.extra_env.iter_exposed() {
            redactor.register_secret(value);
        }
        Ok((request, redactor))
    }
    fn parse(&self, value: &Value) -> ParsedLine {
        let mut parsed = ParsedLine {
            vendor_session_id: value
                .get("conversation_id")
                .and_then(Value::as_str)
                .map(str::to_owned),
            ..Default::default()
        };
        let kind = value
            .get("event")
            .or_else(|| value.get("type"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if kind == "step_update" {
            if value.get("step_type").and_then(Value::as_str) == Some("agent_response")
                && let Some(text) = value.get("text_delta").and_then(Value::as_str)
            {
                parsed.events.push(AgentEvent::TextDelta(text.into()));
            }
            if let Some(text) = value
                .get("thinking_delta")
                .or_else(|| value.get("thought_delta"))
                .and_then(Value::as_str)
            {
                parsed.events.push(AgentEvent::ThinkingDelta(text.into()));
            }
            if value.get("step_type").and_then(Value::as_str) == Some("tool") {
                let info = &value["tool_info"];
                let params = &info["parameters"];
                let path = params
                    .get("Path")
                    .or_else(|| params.get("path"))
                    .and_then(Value::as_str);
                let command = params
                    .get("CommandLine")
                    .or_else(|| params.get("command"))
                    .and_then(Value::as_str);
                let id = value
                    .get("tool_call_id")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                    .unwrap_or_else(|| {
                        format!(
                            "step-{}",
                            value.get("index").and_then(Value::as_u64).unwrap_or(0)
                        )
                    });
                let status = match value.get("status").and_then(Value::as_str).unwrap_or("") {
                    "DONE" | "COMPLETED" => "completed",
                    "ERROR" | "FAILED" => "failed",
                    "ACTIVE" | "RUNNING" => "in_progress",
                    _ => "pending",
                };
                let name = info.get("name").and_then(Value::as_str).unwrap_or("tool");
                let lower = name.to_ascii_lowercase();
                let tool_kind = ["read", "edit", "execute", "search", "fetch"]
                    .into_iter()
                    .find(|kind| lower.contains(kind))
                    .unwrap_or("other");
                parsed.events.push(AgentEvent::ToolCall {
                    id,
                    title: path.or(command).unwrap_or(name).into(),
                    kind: Some(tool_kind.into()),
                    status: Some(status.into()),
                    location: path.map(str::to_owned),
                    input: info.get("parameters").cloned(),
                    output: info.get("output").cloned(),
                });
            }
        } else if kind == "result"
            && value.get("status").and_then(Value::as_str) != Some("ERROR")
            && let Some(text) = value
                .get("response")
                .or_else(|| value.get("result"))
                .or_else(|| value.get("text"))
                .and_then(Value::as_str)
        {
            parsed.result_text = Some(text.into());
            parsed
                .events
                .push(AgentEvent::ResponseSnapshot(text.into()));
        }
        if let Some(u) = value.get("usage") {
            let usage = Usage {
                input_tokens: u.get("input_tokens").and_then(Value::as_u64),
                output_tokens: u.get("output_tokens").and_then(Value::as_u64),
                ..Default::default()
            };
            parsed.events.push(AgentEvent::Usage(usage.clone()));
            parsed.usage = Some(usage);
        }
        parsed
    }
}
