//! Cursor CLI model selection.
use crate::core::Effort;

/// Apply the Cursor model naming convention for a requested reasoning effort.
#[must_use]
pub fn resolve_cursor_effort(model: &str, effort: Effort) -> String {
    if model.starts_with("composer-") || !model.contains('-') {
        return model.to_owned();
    }
    let (base, fast) = model
        .strip_suffix("-fast")
        .map_or((model, ""), |base| (base, "-fast"));
    let extra_high = base == "gpt-5.5" || base.starts_with("gpt-5.5-");
    let requested = if effort == Effort::XHigh && extra_high {
        "extra-high"
    } else {
        effort.as_str()
    };
    let stem = base.strip_suffix("-extra-high").or_else(|| {
        let (stem, suffix) = base.rsplit_once('-')?;
        matches!(suffix, "none" | "low" | "medium" | "high" | "xhigh" | "max").then_some(stem)
    });
    if let Some(stem) = stem {
        format!("{stem}-{requested}{fast}")
    } else if effort == Effort::Medium && !extra_high {
        model.to_owned()
    } else {
        format!("{base}-{requested}{fast}")
    }
}

use crate::{
    core::{AgentError, AgentEvent, SessionConfig, TurnInput, Vendor},
    driver::{
        cliturn::{CliTurnSession, CliTurnSpec, ParsedLine, prompt_text, request},
        proc::ProcessRequest,
    },
    executor::{BoxFuture, ClientHandle, Executor, Session},
};
use noko_redact::Redactor;
use serde_json::Value;
use std::sync::Arc;

/// Cursor CLI executor.
#[derive(Default)]
pub struct CursorDriver;
struct CursorSpec;
impl Executor for CursorDriver {
    fn open_session(
        &self,
        config: SessionConfig,
        _client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            request(&config, Vendor::Cursor, Vec::new(), None)?;
            if config.tool_policy_preset.is_some() {
                return Err(AgentError::InvalidParams(
                    "tool policy unsupported by Cursor".into(),
                ));
            }
            Ok(Box::new(CliTurnSession::new(config, Arc::new(CursorSpec))) as Box<dyn Session>)
        })
    }
}
impl CliTurnSpec for CursorSpec {
    fn build(
        &self,
        config: &SessionConfig,
        input: &TurnInput,
        id: Option<&str>,
    ) -> Result<(ProcessRequest, Redactor), AgentError> {
        let mut args = vec![
            "--print".into(),
            "--output-format".into(),
            "stream-json".into(),
        ];
        if let Some(id) = id {
            args.extend(["--resume".into(), id.into()]);
        }
        if let Some(model) = input.model_override.as_ref().or(config.model.as_ref()) {
            let model = input.effort_override.or(config.effort).map_or_else(
                || model.clone(),
                |effort| resolve_cursor_effort(model, effort),
            );
            args.extend(["--model".into(), model]);
        }
        args.extend(config.arguments.clone());
        args.extend(["--".into(), prompt_text(config, input)]);
        let request = request(config, Vendor::Cursor, args, None)?;
        let mut redactor = Redactor::new();
        for (_, value) in request.extra_env.iter_exposed() {
            redactor.register_secret(value);
        }
        Ok((request, redactor))
    }
    fn parse(&self, value: &Value) -> ParsedLine {
        let mut parsed = ParsedLine {
            vendor_session_id: value
                .get("session_id")
                .and_then(Value::as_str)
                .map(str::to_owned),
            ..Default::default()
        };
        let kind = value.get("type").and_then(Value::as_str).unwrap_or("");
        if value.get("subtype").and_then(Value::as_str) == Some("delta") {
            if let Some(text) = value.get("text").and_then(Value::as_str) {
                parsed.events.push(AgentEvent::TextDelta(text.into()));
            }
        } else if kind == "result" || kind == "text" {
            if let Some(text) = value
                .get("result")
                .or_else(|| value.get("text"))
                .and_then(Value::as_str)
            {
                parsed.result_text = Some(text.into());
                parsed
                    .events
                    .push(AgentEvent::ResponseSnapshot(text.into()));
            }
        } else if kind == "tool_call" {
            let id = value
                .get("call_id")
                .or_else(|| value.get("id"))
                .and_then(Value::as_str)
                .unwrap_or("");
            parsed.events.push(AgentEvent::ToolCall {
                id: id.into(),
                title: "Tool call".into(),
                kind: None,
                status: value
                    .get("subtype")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                location: None,
                input: value.get("tool_call").cloned(),
                output: None,
            });
        }
        parsed
    }
}
