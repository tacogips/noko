use super::endpoint;
use super::events::parse_event;
use super::history::{History, PendingTurn};
use crate::core::{
    AgentError, AgentEvent, CursorApiOptions, SessionConfig, ToolPolicyPreset, TurnInput,
    TurnResult, Usage, Vendor,
};
use crate::driver::httpturn::{
    DestinationTransport, HttpRequest, MAX_SSE_LINE_BYTES, SSE_IDLE_TIMEOUT,
    StreamingHttpTransport, TransportFailure, consume_sse, execute_buffered_with_retry,
    execute_streaming_with_retry, read_error_excerpt,
};
use crate::executor::{BoxFuture, EventSink, Session};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, header};
use http_body_util::BodyExt;
use noko_clock::Clock;
use noko_redact::Redactor;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum HttpVendor {
    OpenAi,
    Anthropic,
    Gemini,
    OpenRouter,
    CursorApi,
}
impl HttpVendor {
    fn as_vendor(self) -> Vendor {
        match self {
            Self::OpenAi => Vendor::OpenAi,
            Self::Anthropic => Vendor::Anthropic,
            Self::Gemini => Vendor::Gemini,
            Self::OpenRouter => Vendor::OpenRouter,
            Self::CursorApi => Vendor::CursorApi,
        }
    }
}
pub(crate) struct VendorSession {
    vendor: HttpVendor,
    config: SessionConfig,
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
    id: Option<String>,
    worker_max_tokens: Option<u32>,
    /// Prior turns replayed to the vendors that keep no conversation state.
    history: History,
}
impl VendorSession {
    pub(crate) fn new(
        vendor: HttpVendor,
        config: SessionConfig,
        transport: Arc<dyn StreamingHttpTransport>,
        clock: Arc<dyn Clock>,
    ) -> Self {
        let id = if vendor == HttpVendor::CursorApi {
            None
        } else {
            config.vendor_session_id.clone()
        };
        Self {
            vendor,
            config,
            transport,
            clock,
            id,
            worker_max_tokens: None,
            history: History::default(),
        }
    }
    pub(crate) fn with_worker_max_tokens(mut self, max_tokens: u32) -> Self {
        self.worker_max_tokens = Some(max_tokens);
        self
    }
    async fn run(
        &mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &dyn EventSink,
    ) -> Result<TurnResult, AgentError> {
        if self.config.protocol_version != crate::core::AGENT_PROTOCOL_VERSION {
            return Err(AgentError::UnsupportedProtocolVersion(
                self.config.protocol_version.clone(),
            ));
        }
        if let Some(preset) = self.config.tool_policy_preset
            && !crate::policy::supports_preset(self.vendor.as_vendor(), preset)
        {
            return Err(AgentError::InvalidParams(
                "unsupported tool policy preset".into(),
            ));
        }
        if self.vendor == HttpVendor::CursorApi
            && (!input.images.is_empty()
                || self.config.web_search
                || self.config.tool_policy_preset == Some(ToolPolicyPreset::WebSearch))
        {
            return Err(AgentError::InvalidParams(
                "Cursor API does not support images or web search".into(),
            ));
        }
        if self.vendor == HttpVendor::OpenAi
            && input.images.iter().any(|i| {
                i.data_base64
                    .as_ref()
                    .is_some_and(|v| v.len() > 20 * 1024 * 1024)
            })
        {
            return Err(AgentError::InvalidParams(
                "encoded image exceeds 20 MiB".into(),
            ));
        }
        let (default_base, key_name) = match self.vendor {
            HttpVendor::OpenAi => ("https://api.openai.com/v1", "OPENAI_API_KEY"),
            HttpVendor::Anthropic => ("https://api.anthropic.com/v1", "ANTHROPIC_API_KEY"),
            HttpVendor::Gemini => (
                "https://generativelanguage.googleapis.com/v1beta",
                "GEMINI_API_KEY",
            ),
            HttpVendor::OpenRouter => ("https://openrouter.ai/api/v1", "OPENROUTER_API_KEY"),
            HttpVendor::CursorApi => ("https://api.cursor.com/v0", "CURSOR_API_KEY"),
        };
        let key_name = self.config.api_key_env.as_deref().unwrap_or(key_name);
        let key = self
            .config
            .env
            .get(key_name)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| AgentError::InvalidParams(format!("missing credential {key_name}")))?;
        let mut redactor = Redactor::with_min_secret_len(1);
        redactor.register_secret(key.clone());
        let base = self
            .config
            .base_url
            .as_deref()
            .unwrap_or(default_base)
            .trim_end_matches('/');
        let destination = endpoint::admit(base, self.transport.admits_loopback())?;
        let model = input
            .model_override
            .as_deref()
            .or(self.config.model.as_deref())
            .unwrap_or("");
        let web = match self.config.tool_policy_preset {
            Some(ToolPolicyPreset::NoTools | ToolPolicyPreset::ShellReadonly) => false,
            Some(ToolPolicyPreset::WebSearch) => true,
            None => self.config.web_search,
        };
        let mut headers = HeaderMap::new();
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        let mut pending = None;
        let (url, mut body) = match self.vendor {
            HttpVendor::OpenAi => {
                auth(&mut headers, &format!("Bearer {key}"))?;
                let mut content = vec![json!({"type":"input_text","text":input.prompt})];
                for image in &input.images {
                    let data = image
                        .data_base64
                        .as_deref()
                        .ok_or_else(|| AgentError::InvalidParams("image data required".into()))?;
                    content.push(json!({"type":"input_image","image_url":format!("data:{};base64,{}", image.mime_type, data)}));
                }
                let mut body = json!({"model":model,"input":[{"role":"user","content":content}],"stream":true});
                if let Some(max) = self.worker_max_tokens {
                    body["max_output_tokens"] = json!(max);
                }
                if let Some(system) = &self.config.system_prompt {
                    body["instructions"] = json!(system);
                }
                if let Some(id) = &self.id {
                    body["previous_response_id"] = json!(id);
                }
                if web {
                    body["tools"] = json!([{"type":"web_search"}]);
                }
                (format!("{base}/responses"), body)
            }
            HttpVendor::Anthropic => {
                secret_header(&mut headers, "x-api-key", key)?;
                headers.insert("anthropic-version", HeaderValue::from_static("2023-06-01"));
                let mut content = vec![json!({"type":"text","text":input.prompt})];
                for image in &input.images {
                    let data = image
                        .data_base64
                        .as_deref()
                        .ok_or_else(|| AgentError::InvalidParams("image data required".into()))?;
                    content.push(json!({"type":"image","source":{"type":"base64","media_type":image.mime_type,"data":data}}));
                }
                let text_only = json!({"role":"user","content":[content[0].clone()]});
                let user = json!({"role":"user","content":content});
                let mut body = json!({"model":model,"messages":self.history.messages_with(&user),"max_tokens":4096,"stream":true});
                pending = Some(PendingTurn {
                    user,
                    user_text_only: text_only,
                });
                if let Some(max) = self.worker_max_tokens {
                    body["max_tokens"] = json!(max);
                }
                if let Some(system) = &self.config.system_prompt {
                    body["system"] = json!(system);
                }
                if web {
                    body["tools"] = json!([{"type":"web_search_20250305","name":"web_search"}]);
                }
                (format!("{base}/messages"), body)
            }
            HttpVendor::Gemini => {
                secret_header(&mut headers, "x-goog-api-key", key)?;
                let mut parts = vec![json!({"text":input.prompt})];
                for image in &input.images {
                    let data = image
                        .data_base64
                        .as_deref()
                        .ok_or_else(|| AgentError::InvalidParams("image data required".into()))?;
                    parts.push(json!({"inlineData":{"mimeType":image.mime_type,"data":data}}));
                }
                let text_only = json!({"role":"user","parts":[parts[0].clone()]});
                let user = json!({"role":"user","parts":parts});
                let mut body = json!({"contents":self.history.messages_with(&user)});
                pending = Some(PendingTurn {
                    user,
                    user_text_only: text_only,
                });
                if let Some(system) = &self.config.system_prompt {
                    body["systemInstruction"] = json!({"parts":[{"text":system}]});
                }
                if let Some(max) = self.worker_max_tokens {
                    body["generationConfig"] = json!({"maxOutputTokens":max});
                }
                if web {
                    body["tools"] = json!([{"google_search":{}}]);
                }
                let mut url =
                    url::Url::parse(&format!("{base}/models/{model}:streamGenerateContent"))
                        .map_err(|_| AgentError::InvalidParams("invalid Gemini endpoint".into()))?;
                url.query_pairs_mut().append_pair("alt", "sse");
                (url.to_string(), body)
            }
            HttpVendor::OpenRouter => {
                auth(&mut headers, &format!("Bearer {key}"))?;
                let mut content = vec![json!({"type":"text","text":input.prompt})];
                for image in &input.images {
                    let data = image
                        .data_base64
                        .as_deref()
                        .ok_or_else(|| AgentError::InvalidParams("image data required".into()))?;
                    content.push(json!({"type":"image_url","image_url":{"url":format!("data:{};base64,{}",image.mime_type,data)}}));
                }
                let text_only = json!({"role":"user","content":[content[0].clone()]});
                let user = json!({"role":"user","content":content});
                let mut messages = self.history.messages_with(&user);
                if let Some(system) = &self.config.system_prompt {
                    messages.insert(0, json!({"role":"system","content":system}));
                }
                let mut body = json!({"model":model,"messages":messages,"stream":true,"stream_options":{"include_usage":true},"usage":{"include":true}});
                pending = Some(PendingTurn {
                    user,
                    user_text_only: text_only,
                });
                if web {
                    body["plugins"] = json!([{"id":"web"}]);
                }
                (format!("{base}/chat/completions"), body)
            }
            HttpVendor::CursorApi => {
                let encoded = STANDARD.encode(format!("{key}:"));
                redactor.register_secret(encoded.clone());
                auth(&mut headers, &format!("Basic {encoded}"))?;
                let mut body = json!({"prompt":{"text":input.prompt}});
                if !model.is_empty() {
                    body["model"] = json!(model);
                }
                let opts = cursor_options(&self.config);
                if let Some(repo) = opts.repository_url.filter(|s| !s.is_empty()) {
                    let mut item = json!({"url":repo});
                    if let Some(r) = opts.starting_ref.filter(|s| !s.is_empty()) {
                        item["startingRef"] = json!(r);
                    }
                    body["repos"] = json!([item]);
                }
                if let Some(v) = opts.work_on_current_branch {
                    body["workOnCurrentBranch"] = json!(v);
                }
                if let Some(v) = opts.auto_create_pr {
                    body["autoCreatePr"] = json!(v);
                }
                (format!("{base}/agents"), body)
            }
        };
        body.sort_all_objects();
        let req = HttpRequest {
            method: Method::POST,
            url,
            headers,
            body: Bytes::from(
                serde_json::to_vec(&body).map_err(|e| AgentError::Internal(e.to_string()))?,
            ),
            timeout: None,
        };
        let transport = DestinationTransport {
            inner: self.transport.as_ref(),
            destination,
        };
        if self.vendor == HttpVendor::CursorApi {
            let response = execute_buffered_with_retry(
                &transport,
                req,
                65_536,
                false,
                self.config.retry,
                self.clock.as_ref(),
                &cancel,
            )
            .await
            .map_err(|e| transport_error(e, &redactor))?;
            if !(200..300).contains(&response.status) {
                return Err(http_error(
                    response.status,
                    redactor
                        .scrub_response(&String::from_utf8_lossy(&response.body))
                        .unwrap_or_default()
                        .chars()
                        .take(500)
                        .collect(),
                ));
            }
            let value: Value =
                serde_json::from_slice(&response.body).map_err(|_| AgentError::Protocol {
                    code: -32012,
                    message: "invalid Cursor API response".into(),
                })?;
            let id = value["id"].as_str().map(str::to_owned);
            let text = value["result"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| {
                    ["id", "status", "latestRunId", "url"]
                        .iter()
                        .filter_map(|key| value[*key].as_str().map(|v| format!("{key}: {v}")))
                        .collect::<Vec<_>>()
                        .join(", ")
                });
            sink.emit(AgentEvent::ResponseSnapshot(text.clone()))
                .await?;
            self.id = id.clone();
            return Ok(TurnResult {
                result_text: text,
                vendor_session_id: id,
                usage: None,
                stop_reason: "end_turn".into(),
            });
        }
        let response = execute_streaming_with_retry(
            &transport,
            req,
            true,
            self.config.retry,
            self.clock.as_ref(),
            &cancel,
        )
        .await
        .map_err(|e| transport_error(e, &redactor))?;
        if !(200..300).contains(&response.status) {
            let excerpt = read_error_excerpt(response.body, &redactor, &cancel)
                .await
                .map_err(|e| transport_error(e, &redactor))?;
            return Err(http_error(response.status, excerpt));
        }
        let mut text = String::new();
        let mut id = self.id.clone();
        let mut usage = None;
        let mut stop_reason = if self.worker_max_tokens.is_some() {
            "missing_terminal"
        } else {
            "end_turn"
        }
        .to_string();
        let (tx, mut rx) = tokio::sync::mpsc::channel(1024);
        let (chunks_tx, chunks_rx) = tokio::sync::mpsc::channel(1);
        let stream_cancel = cancel.child_token();
        let mut overflow = false;
        let result = {
            let pump = rechunk(response.body, chunks_tx);
            tokio::pin!(pump);
            let mut pump_done = false;
            let stream = consume_sse(
                crate::driver::httpturn::HttpBodyStream::Chunks(chunks_rx),
                SSE_IDLE_TIMEOUT,
                MAX_SSE_LINE_BYTES,
                self.clock.as_ref(),
                &stream_cancel,
                |event| {
                    if event.data == "[DONE]" {
                        return;
                    }
                    if tx.try_send(event).is_err() {
                        overflow = true;
                        stream_cancel.cancel();
                    }
                },
            );
            tokio::pin!(stream);
            let result = loop {
                tokio::select! {
                    biased;
                    Some(event) = rx.recv() => {
                        deliver(self.vendor, event, &mut text, &mut id, &mut usage, &mut stop_reason, sink, &cancel, &redactor, self.worker_max_tokens.is_some()).await?;
                    }
                    result = &mut stream => break result,
                    () = &mut pump, if !pump_done => pump_done = true,
                }
            };
            while let Ok(event) = rx.try_recv() {
                deliver(
                    self.vendor,
                    event,
                    &mut text,
                    &mut id,
                    &mut usage,
                    &mut stop_reason,
                    sink,
                    &cancel,
                    &redactor,
                    self.worker_max_tokens.is_some(),
                )
                .await?;
            }
            result
        };
        if overflow {
            return Err(AgentError::Protocol {
                code: -32012,
                message: "too many events in one stream chunk".into(),
            });
        }
        result.map_err(|e| transport_error(e, &redactor))?;
        self.id = id.clone();
        if let Some(pending) = pending
            && matches!(stop_reason.as_str(), "end_turn" | "max_tokens")
            && !text.is_empty()
        {
            let reply = assistant_message(self.vendor, &text);
            self.history.record(pending, reply);
        }
        Ok(TurnResult {
            result_text: text,
            vendor_session_id: id,
            usage,
            stop_reason,
        })
    }
}
async fn rechunk(
    mut body: crate::driver::httpturn::HttpBodyStream,
    tx: tokio::sync::mpsc::Sender<Result<Bytes, String>>,
) {
    loop {
        let chunk = match &mut body {
            crate::driver::httpturn::HttpBodyStream::Chunks(rx) => rx.recv().await,
            crate::driver::httpturn::HttpBodyStream::Incoming(incoming) => loop {
                match incoming.frame().await {
                    Some(Ok(frame)) => {
                        if let Ok(data) = frame.into_data() {
                            break Some(Ok(data));
                        }
                    }
                    Some(Err(error)) => break Some(Err(error.to_string())),
                    None => break None,
                }
            },
        };
        match chunk {
            Some(Ok(data)) => {
                for chunk in data.chunks(1024) {
                    if tx.send(Ok(Bytes::copy_from_slice(chunk))).await.is_err() {
                        return;
                    }
                }
            }
            Some(Err(error)) => {
                let _ = tx.send(Err(error)).await;
                return;
            }
            None => return,
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn deliver(
    vendor: HttpVendor,
    event: crate::driver::httpturn::SseEvent,
    text: &mut String,
    id: &mut Option<String>,
    usage: &mut Option<Usage>,
    stop: &mut String,
    sink: &dyn EventSink,
    cancel: &CancellationToken,
    redactor: &Redactor,
    strict_terminal: bool,
) -> Result<(), AgentError> {
    let Ok(value) = serde_json::from_str::<Value>(&event.data) else {
        return Ok(());
    };
    let kind = value["type"].as_str().unwrap_or("");
    let failed = match vendor {
        HttpVendor::OpenAi => kind == "response.failed" || kind == "error",
        HttpVendor::Anthropic => kind == "error",
        HttpVendor::Gemini | HttpVendor::OpenRouter => {
            value.get("error").is_some_and(|v| !v.is_null())
        }
        HttpVendor::CursorApi => false,
    };
    if failed {
        let detail = value
            .pointer("/response/error/message")
            .or_else(|| value.pointer("/error/message"))
            .or_else(|| value.get("message"))
            .and_then(Value::as_str)
            .unwrap_or("provider stream error");
        return Err(AgentError::Transport {
            code: -32010,
            message: redactor
                .scrub_response(detail)
                .unwrap_or_default()
                .chars()
                .take(500)
                .collect(),
            unknown_outcome: true,
        });
    }
    let mut events = Vec::new();
    parse_event(vendor, &value, text, id, usage, stop, &mut events);
    if strict_terminal {
        let raw = match vendor {
            HttpVendor::OpenAi => value.pointer("/response/status"),
            HttpVendor::Anthropic => value.pointer("/delta/stop_reason"),
            HttpVendor::Gemini => value.pointer("/candidates/0/finishReason"),
            _ => None,
        }
        .and_then(Value::as_str);
        if let Some(raw) = raw {
            *stop = match (vendor, raw) {
                (HttpVendor::OpenAi, "completed")
                | (HttpVendor::Anthropic, "end_turn" | "stop_sequence")
                | (HttpVendor::Gemini, "STOP") => "end_turn",
                _ => "unexpected_terminal",
            }
            .into();
        }
    }
    for event in events {
        tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(AgentError::Cancelled),
            result = sink.emit(event) => result?,
        }
    }
    Ok(())
}

/// The assistant half of a stored turn, in the vendor's own message shape.
fn assistant_message(vendor: HttpVendor, text: &str) -> Value {
    match vendor {
        HttpVendor::Anthropic => {
            json!({"role":"assistant","content":[{"type":"text","text":text}]})
        }
        HttpVendor::Gemini => json!({"role":"model","parts":[{"text":text}]}),
        _ => json!({"role":"assistant","content":text}),
    }
}
fn secret_header(
    headers: &mut HeaderMap,
    name: &'static str,
    value: &str,
) -> Result<(), AgentError> {
    let mut value = HeaderValue::from_str(value)
        .map_err(|_| AgentError::InvalidParams("invalid credential header".into()))?;
    value.set_sensitive(true);
    headers.insert(name, value);
    Ok(())
}
fn auth(headers: &mut HeaderMap, value: &str) -> Result<(), AgentError> {
    secret_header(headers, "authorization", value)
}
fn cursor_options(config: &SessionConfig) -> CursorApiOptions {
    let mut opts = config.cursor_api.clone().unwrap_or_default();
    if opts.repository_url.is_none() {
        opts.repository_url = config.env.get("CURSOR_REPOSITORY_URL").cloned();
    }
    if opts.starting_ref.is_none() {
        opts.starting_ref = config.env.get("CURSOR_STARTING_REF").cloned();
    }
    if opts.work_on_current_branch.is_none() {
        opts.work_on_current_branch = config
            .env
            .get("CURSOR_WORK_ON_CURRENT_BRANCH")
            .and_then(|v| v.parse().ok());
    }
    if opts.auto_create_pr.is_none() {
        opts.auto_create_pr = config
            .env
            .get("CURSOR_AUTO_CREATE_PR")
            .and_then(|v| v.parse().ok());
    }
    opts
}
fn http_error(status: u16, excerpt: String) -> AgentError {
    AgentError::Transport {
        code: -32010,
        message: format!("HTTP {status}: {excerpt}"),
        unknown_outcome: false,
    }
}
fn transport_error(error: TransportFailure, redactor: &Redactor) -> AgentError {
    if error == TransportFailure::Cancelled {
        return AgentError::Cancelled;
    }
    let unknown = matches!(
        error,
        TransportFailure::Transport {
            bytes_written: true,
            ..
        } | TransportFailure::BodyIo(_)
            | TransportFailure::IdleTimeout
    );
    AgentError::Transport {
        code: -32010,
        message: redactor
            .scrub_response(&format!("{error:?}"))
            .unwrap_or_default()
            .chars()
            .take(500)
            .collect(),
        unknown_outcome: unknown,
    }
}
impl Session for VendorSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(self.run(cancel, input, sink))
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Err(AgentError::InterruptUnsupported) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        self.id.as_deref()
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}

#[cfg(test)]
mod usage_total_tests {
    use super::*;

    #[test]
    fn http_vendors_keep_their_reported_total() {
        let total = |vendor, event: Value| {
            let (mut text, mut id, mut usage, mut stop) = Default::default();
            parse_event(
                vendor,
                &event,
                &mut text,
                &mut id,
                &mut usage,
                &mut stop,
                &mut Vec::new(),
            );
            let usage: Option<Usage> = usage;
            usage.and_then(|usage| usage.total_tokens)
        };
        let chat = json!({"usage":{"prompt_tokens":7,"completion_tokens":3,"total_tokens":42}});
        assert_eq!(total(HttpVendor::OpenRouter, chat), Some(42));
        let responses =
            json!({"response":{"usage":{"input_tokens":7,"output_tokens":3,"total_tokens":42}}});
        assert_eq!(total(HttpVendor::OpenAi, responses), Some(42));
        let gemini = json!({"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":3,"totalTokenCount":42}});
        assert_eq!(total(HttpVendor::Gemini, gemini), Some(42));
        let anthropic = json!({"usage":{"input_tokens":7,"output_tokens":3}});
        assert_eq!(total(HttpVendor::Anthropic, anthropic), None);
    }
}
