//! Common process-per-turn CLI session.
use crate::{
    core::{AgentError, AgentEvent, SessionConfig, TurnInput, TurnResult, Usage},
    driver::proc::{ProcessError, ProcessRequest, run_streaming_lines},
    executor::{BoxFuture, EventSink, Session},
};
use noko_redact::Redactor;
use serde_json::Value;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

/// A parsed vendor record.
#[derive(Default)]
pub struct ParsedLine {
    pub events: Vec<AgentEvent>,
    pub vendor_session_id: Option<String>,
    pub result_text: Option<String>,
    pub usage: Option<Usage>,
}
/// Vendor-specific command construction and stream decoding.
pub trait CliTurnSpec: Send + Sync {
    fn build(
        &self,
        config: &SessionConfig,
        input: &TurnInput,
        id: Option<&str>,
    ) -> Result<(ProcessRequest, Redactor), AgentError>;
    fn parse(&self, value: &Value) -> ParsedLine;
    /// Whether text deltas build the final result text until a record
    /// supplies `result_text`, which then replaces what was accumulated.
    fn accumulates_text_deltas(&self) -> bool {
        false
    }
}
/// Session that starts a fresh child for each prompt.
pub struct CliTurnSession {
    pub config: SessionConfig,
    pub spec: Arc<dyn CliTurnSpec>,
    pub vendor_session_id: Option<String>,
}
impl CliTurnSession {
    pub fn new(config: SessionConfig, spec: Arc<dyn CliTurnSpec>) -> Self {
        let vendor_session_id = config.vendor_session_id.clone();
        Self {
            config,
            spec,
            vendor_session_id,
        }
    }
}
impl Session for CliTurnSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(AgentError::Cancelled);
            }
            let (request, mut redactor) =
                self.spec
                    .build(&self.config, &input, self.vendor_session_id.as_deref())?;
            for (_, value) in request.extra_env.iter_exposed() {
                redactor.register_secret(value);
            }
            // Credentials are scrubbed from stderr and from decoded output. The
            // output redactor holds only credentials: other child variables such
            // as identifiers or endpoints may legitimately appear in a reply.
            let mut credentials = Redactor::new();
            for value in credential_values(&request, self.config.api_key_env.as_deref()) {
                redactor.register_secret(value);
                credentials.register_secret(value);
            }
            let spec = Arc::clone(&self.spec);
            let accumulate = self.spec.accumulates_text_deltas();
            let (tx, mut rx) = tokio::sync::mpsc::channel(1);
            let process_cancel = cancel.child_token();
            let run = run_streaming_lines(
                request,
                process_cancel.clone(),
                Arc::new(noko_clock::SystemClock),
                &redactor,
                move |line| {
                    let value = serde_json::from_slice::<Value>(&line).ok();
                    let parsed = value.map(|mut value| {
                        redact_strings(&credentials, &mut value);
                        spec.parse(&value)
                    });
                    let tx = tx.clone();
                    Box::pin(async move {
                        if let Some(parsed) = parsed {
                            let _ = tx.send(parsed).await;
                        }
                        Ok(())
                    })
                },
            );
            tokio::pin!(run);
            let mut observed_id = None;
            let mut result_text = String::new();
            let mut usage = None;
            let outcome = loop {
                tokio::select! {
                    biased;
                    result = &mut run => break result,
                    parsed = rx.recv() => if let Some(parsed) = parsed
                        && let Err(error) = deliver(parsed, accumulate, &mut observed_id, &mut result_text, &mut usage, sink, &cancel).await {
                            process_cancel.cancel();
                            drop(rx);
                            let _ = run.await;
                            return Err(error);
                    },
                }
            };
            outcome.map_err(|e| match e {
                ProcessError::Cancelled => AgentError::Cancelled,
                other => AgentError::Process(other.to_string()),
            })?;
            while let Ok(parsed) = rx.try_recv() {
                deliver(
                    parsed,
                    accumulate,
                    &mut observed_id,
                    &mut result_text,
                    &mut usage,
                    sink,
                    &cancel,
                )
                .await?;
            }
            if cancel.is_cancelled() {
                return Err(AgentError::Cancelled);
            }
            if observed_id.is_some() {
                self.vendor_session_id = observed_id;
            }
            Ok(TurnResult {
                result_text,
                vendor_session_id: self.vendor_session_id.clone(),
                usage,
                stop_reason: "end_turn".into(),
            })
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Err(AgentError::InterruptUnsupported) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        self.vendor_session_id.as_deref()
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}

/// Values of the child variables that carry credentials.
fn credential_values<'a>(
    request: &'a ProcessRequest,
    api_key_env: Option<&'a str>,
) -> impl Iterator<Item = &'a str> {
    request
        .env
        .iter()
        .map(|(name, value)| (name.as_str(), value.as_str()))
        .chain(request.extra_env.iter_exposed())
        .filter(move |(name, _)| Some(*name) == api_key_env || is_credential_name(name))
        .map(|(_, value)| value)
}

fn is_credential_name(name: &str) -> bool {
    let name = name.to_ascii_uppercase();
    [
        "API_KEY",
        "APIKEY",
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "ACCESS_KEY",
        "PRIVATE_KEY",
    ]
    .iter()
    .any(|suffix| name.ends_with(suffix))
}

/// Redact string values in place, leaving keys and structure for the parser.
fn redact_strings(redactor: &Redactor, value: &mut Value) {
    match value {
        Value::String(text) => *text = redactor.redact_str(text),
        Value::Array(items) => items
            .iter_mut()
            .for_each(|item| redact_strings(redactor, item)),
        Value::Object(fields) => fields
            .values_mut()
            .for_each(|item| redact_strings(redactor, item)),
        _ => {}
    }
}

/// Validate a driver and construct the common process request.
pub fn request(
    config: &SessionConfig,
    vendor: crate::core::Vendor,
    args: Vec<String>,
    stdin: Option<Vec<u8>>,
) -> Result<ProcessRequest, AgentError> {
    if config.protocol_version != crate::core::AGENT_PROTOCOL_VERSION {
        return Err(AgentError::UnsupportedProtocolVersion(
            config.protocol_version.clone(),
        ));
    }
    if config.vendor != vendor {
        return Err(AgentError::InvalidParams("incorrect vendor".into()));
    }
    Ok(ProcessRequest {
        executable: crate::env::resolve_vendor_executable(
            vendor,
            config.executable.as_deref(),
            &config.env,
        )?,
        args,
        cwd: config.working_dir.clone(),
        env: config.env.clone(),
        extra_env: config.extra_env.clone(),
        stdin,
        kill_grace: crate::driver::proc::DEFAULT_KILL_GRACE,
        max_stdout_line_bytes: crate::driver::proc::MAX_STREAM_LINE_BYTES,
        max_stderr_line_bytes: crate::driver::proc::MAX_STREAM_LINE_BYTES,
    })
}
/// Combine the optional system prompt with user text.
pub fn prompt_text(config: &SessionConfig, input: &TurnInput) -> String {
    config.system_prompt.as_ref().map_or_else(
        || input.prompt.clone(),
        |system| format!("{system}\n\n{}", input.prompt),
    )
}

fn merge_usage(current: &mut Option<Usage>, incoming: Usage) {
    let usage = current.get_or_insert_with(Usage::default);
    if incoming.input_tokens.is_some() {
        usage.input_tokens = incoming.input_tokens;
    }
    if incoming.output_tokens.is_some() {
        usage.output_tokens = incoming.output_tokens;
    }
    if incoming.cached_input_tokens.is_some() {
        usage.cached_input_tokens = incoming.cached_input_tokens;
    }
    if incoming.total_tokens.is_some() {
        usage.total_tokens = incoming.total_tokens;
    }
    if incoming.reasoning_output_tokens.is_some() {
        usage.reasoning_output_tokens = incoming.reasoning_output_tokens;
    }
    if incoming.context_used.is_some() {
        usage.context_used = incoming.context_used;
    }
    if incoming.context_window.is_some() {
        usage.context_window = incoming.context_window;
    }
    if incoming.cost_usd.is_some() {
        usage.cost_usd = incoming.cost_usd;
    }
}

async fn deliver(
    parsed: ParsedLine,
    accumulate: bool,
    observed_id: &mut Option<String>,
    result_text: &mut String,
    usage: &mut Option<Usage>,
    sink: &dyn EventSink,
    cancel: &CancellationToken,
) -> Result<(), AgentError> {
    if cancel.is_cancelled() {
        return Err(AgentError::Cancelled);
    }
    if let Some(id) = parsed.vendor_session_id {
        *observed_id = Some(id);
    }
    if let Some(text) = parsed.result_text {
        *result_text = text;
    } else if accumulate {
        for event in &parsed.events {
            if let AgentEvent::TextDelta(delta) = event {
                result_text.push_str(delta);
            }
        }
    }
    if let Some(value) = parsed.usage {
        merge_usage(usage, value);
    }
    for event in parsed.events {
        let event = match event {
            AgentEvent::Usage(value) => {
                merge_usage(usage, value);
                AgentEvent::Usage(usage.clone().unwrap_or_default())
            }
            other => other,
        };
        tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(AgentError::Cancelled),
            result = sink.emit(event) => result?,
        }
    }
    if cancel.is_cancelled() {
        return Err(AgentError::Cancelled);
    }
    Ok(())
}

#[cfg(test)]
mod usage_tests {
    use super::*;

    #[test]
    fn a_later_partial_report_keeps_the_vendor_total() {
        let mut current = None;
        merge_usage(
            &mut current,
            Usage {
                total_tokens: Some(42),
                ..Usage::default()
            },
        );
        merge_usage(
            &mut current,
            Usage {
                context_used: Some(1),
                ..Usage::default()
            },
        );
        assert_eq!(current.and_then(|usage| usage.total_tokens), Some(42));
    }
}
