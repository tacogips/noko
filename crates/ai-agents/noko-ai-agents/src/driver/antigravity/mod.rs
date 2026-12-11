//! Antigravity CLI driver.
mod wire;

use crate::{
    core::{AgentError, SessionConfig, TurnInput, Vendor},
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
        wire::parse(value)
    }
    fn accumulates_text_deltas(&self) -> bool {
        true
    }
}

#[cfg(test)]
mod usage_tests {
    use super::*;

    #[test]
    fn reported_total_is_kept_and_never_derived() {
        let total = |usage: Value| {
            AntigravitySpec
                .parse(&serde_json::json!({"usage": usage}))
                .usage
                .and_then(|usage| usage.total_tokens)
        };
        assert_eq!(
            total(serde_json::json!({"input_tokens":7,"output_tokens":3,"total_tokens":42})),
            Some(42)
        );
        assert_eq!(
            total(serde_json::json!({"input_tokens":7,"output_tokens":3})),
            None
        );
    }
}
