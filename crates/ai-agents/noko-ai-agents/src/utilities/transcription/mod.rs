use crate::{
    core::{EnvMap, Vendor},
    driver::httpturn::{HttpRequest, StreamingHttpTransport},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method,
    header::{AUTHORIZATION, CONTENT_TYPE},
};
use noko_clock::Clock;
use noko_redact::Redactor;
use std::{path::PathBuf, time::Duration};
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranscriptionFailureKind {
    QuotaExhausted,
    RateLimited,
    ServerError,
    AuthFailed,
    InvalidRequest,
    Transport,
    Unknown,
}
#[derive(Debug)]
pub struct TranscriptionError {
    pub code: i64,
    pub kind: TranscriptionFailureKind,
    pub status: Option<u16>,
    pub retry_after_secs: Option<u64>,
    pub excerpt: String,
    pub raw_body: String,
}
impl std::fmt::Display for TranscriptionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "transcription failed: {}", self.excerpt)
    }
}
impl std::error::Error for TranscriptionError {}
#[derive(Debug, Clone)]
pub struct TranscriptionRequest {
    pub vendor: Vendor,
    pub protocol_version: String,
    pub timeout: Duration,
    pub audio_path: PathBuf,
    pub mime_type: String,
    pub model: Option<String>,
    pub base_url: Option<String>,
    pub api_key_env: Option<String>,
    pub env: EnvMap,
}
/// A host-admitted audio snapshot and host-owned provider configuration.
#[derive(Clone)]
pub struct AdmittedTranscriptionRequest {
    pub vendor: Vendor,
    pub protocol_version: String,
    pub timeout: Duration,
    pub audio: Vec<u8>,
    pub mime_type: String,
    pub model: Option<String>,
    pub base_url: Option<String>,
    pub api_key_env: Option<String>,
    pub env: EnvMap,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transcript {
    pub text: String,
}
pub fn classify_transcription_failure(
    transport_error: bool,
    vendor_quota: bool,
    vendor_rate_limit: bool,
    status: u16,
) -> TranscriptionFailureKind {
    if transport_error {
        TranscriptionFailureKind::Transport
    } else if vendor_quota {
        TranscriptionFailureKind::QuotaExhausted
    } else if vendor_rate_limit {
        TranscriptionFailureKind::RateLimited
    } else if status == 401 || status == 403 {
        TranscriptionFailureKind::AuthFailed
    } else if status == 429 {
        TranscriptionFailureKind::RateLimited
    } else if (500..=599).contains(&status) {
        TranscriptionFailureKind::ServerError
    } else if (400..=499).contains(&status) {
        TranscriptionFailureKind::InvalidRequest
    } else {
        TranscriptionFailureKind::Unknown
    }
}
fn fail(code: i64, message: &str) -> TranscriptionError {
    TranscriptionError {
        code,
        kind: TranscriptionFailureKind::InvalidRequest,
        status: None,
        retry_after_secs: None,
        excerpt: message.into(),
        raw_body: String::new(),
    }
}
fn truncate(text: &str, limit: usize) -> String {
    let mut end = text.len().min(limit);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}
pub async fn transcribe(
    req: TranscriptionRequest,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Transcript, TranscriptionError> {
    transcribe_inner(req, None, transport, clock, cancel).await
}

/// Transcribe an already admitted immutable snapshot without reopening a path.
pub async fn transcribe_admitted(
    req: AdmittedTranscriptionRequest,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Transcript, TranscriptionError> {
    let audio = req.audio;
    let request = TranscriptionRequest {
        vendor: req.vendor,
        protocol_version: req.protocol_version,
        timeout: req.timeout,
        audio_path: PathBuf::new(),
        mime_type: req.mime_type,
        model: req.model,
        base_url: req.base_url,
        api_key_env: req.api_key_env,
        env: req.env,
    };
    transcribe_inner(request, Some(audio), transport, clock, cancel).await
}

async fn transcribe_inner(
    req: TranscriptionRequest,
    audio: Option<Vec<u8>>,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Transcript, TranscriptionError> {
    if !req.vendor.supports_transcription() {
        return Err(fail(-32021, "vendor does not support transcription"));
    }
    if req.protocol_version != "1.0" {
        return Err(fail(-32602, "unsupported protocol version"));
    }
    if req.timeout.is_zero() {
        return Err(fail(-32602, "timeout must be positive"));
    }
    let key = req
        .api_key_env
        .as_deref()
        .or_else(|| req.vendor.default_api_key_env())
        .and_then(|name| req.env.get(name))
        .filter(|key| !key.trim().is_empty())
        .ok_or_else(|| fail(-32602, "credential required"))?;
    if cancel.is_cancelled() {
        return Err(fail(-32602, "cancelled"));
    }
    if let Some(bytes) = &audio {
        if bytes.len() > 25_000_000 {
            return Err(fail(-32602, "invalid audio file"));
        }
    } else {
        let metadata = std::fs::metadata(&req.audio_path)
            .map_err(|_| fail(-32602, "audio file unavailable"))?;
        if !metadata.is_file() || metadata.len() > 25_000_000 {
            return Err(fail(-32602, "invalid audio file"));
        }
    }
    let format = match req.mime_type.to_ascii_lowercase().as_str() {
        "audio/wav" | "audio/x-wav" | "audio/wave" => "wav",
        "audio/mpeg" | "audio/mp3" => "mp3",
        "audio/mp4" | "audio/m4a" | "audio/x-m4a" => "m4a",
        "audio/webm" => "webm",
        "audio/ogg" => "ogg",
        "audio/flac" | "audio/x-flac" => "flac",
        "audio/aac" => "aac",
        _ => return Err(fail(-32602, "invalid audio MIME type")),
    };
    let bytes = match audio {
        Some(bytes) => bytes,
        None => {
            std::fs::read(&req.audio_path).map_err(|_| fail(-32602, "audio file unavailable"))?
        }
    };
    if bytes.len() > 25_000_000 {
        return Err(fail(-32602, "audio file too large"));
    }
    let model = req.model.as_deref().unwrap_or(match req.vendor {
        Vendor::Gemini => "gemini-3.5-flash-lite",
        Vendor::OpenRouter => "openai/gpt-4o-audio-preview",
        _ => "gpt-4o-transcribe",
    });
    if model.is_empty()
        || model
            .bytes()
            .any(|b| !(b.is_ascii_alphanumeric() || b"-._/".contains(&b)))
    {
        return Err(fail(-32602, "invalid model"));
    }
    let base = req.base_url.as_deref().unwrap_or(match req.vendor {
        Vendor::Gemini => "https://generativelanguage.googleapis.com/v1beta",
        Vendor::OpenRouter => "https://openrouter.ai/api/v1",
        _ => "https://api.openai.com/v1",
    });
    let mut headers = HeaderMap::new();
    let instruction = "Transcribe the audio verbatim. Return only the transcription, without commentary, formatting, or translation.";
    let (path, content_type, body) = match req.vendor {
        Vendor::OpenAi => {
            let boundary = format!("noko-{}", uuid::Uuid::new_v4());
            let mut body = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{model}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.{format}\"\r\nContent-Type: {}\r\n\r\n", req.mime_type).into_bytes();
            body.extend_from_slice(&bytes);
            body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
            (
                "audio/transcriptions".to_owned(),
                format!("multipart/form-data; boundary={boundary}"),
                body,
            )
        }
        Vendor::Gemini => {
            headers.insert(
                "x-goog-api-key",
                HeaderValue::from_str(key).map_err(|_| fail(-32602, "invalid credential"))?,
            );
            let mut body = serde_json::json!({"contents":[{"parts":[{"inline_data":{"mime_type":req.mime_type,"data":STANDARD.encode(&bytes)}},{"text":instruction}]}]});
            body.sort_all_objects();
            let body = body.to_string().into_bytes();
            (
                format!("models/{model}:generateContent"),
                "application/json".into(),
                body,
            )
        }
        _ => {
            let mut body = serde_json::json!({"model":model,"messages":[{"role":"user","content":[{"type":"text","text":instruction},{"type":"input_audio","input_audio":{"data":STANDARD.encode(&bytes),"format":format}}]}]});
            body.sort_all_objects();
            let body = body.to_string().into_bytes();
            ("chat/completions".into(), "application/json".into(), body)
        }
    };
    if req.vendor != Vendor::Gemini {
        headers.insert(
            AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {key}"))
                .map_err(|_| fail(-32602, "invalid credential"))?,
        );
    }
    headers.insert(
        CONTENT_TYPE,
        HeaderValue::from_str(&content_type).map_err(|_| fail(-32602, "invalid content type"))?,
    );
    let request = HttpRequest {
        method: Method::POST,
        url: format!("{}/{path}", base.trim_end_matches('/')),
        headers,
        body: Bytes::from(body),
        timeout: Some(req.timeout),
    };
    let response = transport
        .send_buffered(request, 67_108_864, cancel)
        .await
        .map_err(|_| TranscriptionError {
            kind: TranscriptionFailureKind::Transport,
            ..fail(-32010, "transcription transport failed")
        })?;
    let mut redact = Redactor::with_min_secret_len(1);
    redact.register_secret(key.clone());
    if !(200..300).contains(&response.status) {
        let clean = redact
            .scrub_response(&String::from_utf8_lossy(&response.body))
            .unwrap_or_else(|_| "response could not be safely redacted".to_owned());
        let value: serde_json::Value = serde_json::from_slice(&response.body).unwrap_or_default();
        let (vendor_quota, vendor_rate_limit) = provider_failure_signals(&value);
        return Err(TranscriptionError {
            code: -32010,
            kind: classify_transcription_failure(
                false,
                vendor_quota,
                vendor_rate_limit,
                response.status,
            ),
            status: Some(response.status),
            retry_after_secs: noko_httpx::parse_retry_after(
                &response.headers,
                clock.now(),
                Duration::from_secs(86400),
                noko_httpx::RetryAfterAbove::ClampAbove,
            )
            .map(|d| d.as_secs()),
            excerpt: truncate(&clean, 500),
            raw_body: truncate(&clean, 16_384),
        });
    }
    let value: serde_json::Value = serde_json::from_slice(&response.body)
        .map_err(|_| fail(-32010, "invalid transcription response"))?;
    let content = match req.vendor {
        Vendor::OpenAi => value.get("text"),
        Vendor::Gemini => value.pointer("/candidates/0/content/parts"),
        Vendor::OpenRouter => value.pointer("/choices/0/message/content"),
        _ => None,
    }
    .ok_or_else(|| fail(-32010, "invalid transcription response"))?;
    let text = if let Some(s) = content.as_str() {
        s.to_owned()
    } else if let Some(parts) = content.as_array() {
        parts
            .iter()
            .filter_map(|p| p.get("text").and_then(serde_json::Value::as_str))
            .collect::<String>()
    } else {
        return Err(fail(-32010, "invalid transcription response"));
    };
    Ok(Transcript { text })
}

fn provider_failure_signals(value: &serde_json::Value) -> (bool, bool) {
    let error = &value["error"];
    let mut signals: Vec<String> = ["code", "type", "status"]
        .iter()
        .filter_map(|field| error.get(*field).and_then(serde_json::Value::as_str))
        .map(str::to_ascii_lowercase)
        .collect();
    if let Some(details) = error.get("details").and_then(serde_json::Value::as_array) {
        signals.extend(
            details
                .iter()
                .filter_map(|item| item.get("reason").and_then(serde_json::Value::as_str))
                .map(str::to_ascii_lowercase),
        );
    }
    let resource_exhausted = signals
        .iter()
        .any(|signal| signal.contains("resource_exhausted"));
    if resource_exhausted
        && let Some(message) = error.get("message").and_then(serde_json::Value::as_str)
    {
        signals.push(message.to_ascii_lowercase());
    }
    let quota = signals
        .iter()
        .any(|signal| signal.contains("quota") || signal.contains("billing_hard_limit"));
    let rate = resource_exhausted
        || signals.iter().any(|signal| {
            signal.contains("rate_limit")
                || signal.contains("ratelimit")
                || signal.contains("rate limit")
        });
    (quota, rate)
}
