//! Bounded HTTP speech synthesis using host-admitted provider authority.
use crate::driver::httpturn::{HttpRequest, StreamingHttpTransport, TransportFailure};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderValue, Method,
    header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE},
};
use noko_clock::Clock;
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
use url::Url;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Provider {
    OpenAi,
    ElevenLabs,
    Voicevox,
}

/// Provider authority and validated synthesis parameters supplied by the host.
#[derive(Clone)]
pub struct SynthesisRequest {
    pub provider: Provider,
    pub base_url: String,
    pub credential: Option<String>,
    pub text: String,
    pub voice: Option<String>,
    pub model: Option<String>,
    pub language: Option<String>,
    pub instructions: Option<String>,
    pub format: String,
    pub speaker: u32,
    pub max_attempts: u8,
    pub timeout: Duration,
}

/// Deliberately excludes provider responses, URLs, text and credentials.
#[derive(Debug)]
pub struct SynthesisError;
impl std::fmt::Display for SynthesisError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("speech synthesis failed")
    }
}
impl std::error::Error for SynthesisError {}

/// Validate an origin before allowing provider credentials or text to leave the host.
pub fn validate_base_url(base: &str) -> Result<Url, SynthesisError> {
    let url = Url::parse(base).map_err(|_| SynthesisError)?;
    let loopback = match url.host() {
        Some(url::Host::Domain(host)) => host.eq_ignore_ascii_case("localhost"),
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    };
    if !matches!(url.scheme(), "https") && !(url.scheme() == "http" && loopback)
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(SynthesisError);
    }
    Ok(url)
}
fn endpoint(base: &str, parts: &[&str]) -> Result<Url, SynthesisError> {
    let mut url = validate_base_url(base)?;
    {
        let mut segments = url.path_segments_mut().map_err(|_| SynthesisError)?;
        segments.pop_if_empty();
        for part in parts {
            segments.push(part);
        }
    }
    Ok(url)
}
fn headers(req: &SynthesisRequest) -> Result<HeaderMap, SynthesisError> {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    match req.provider {
        Provider::OpenAi => {
            let key = req
                .credential
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or(SynthesisError)?;
            headers.insert(
                AUTHORIZATION,
                HeaderValue::from_str(&format!("Bearer {key}")).map_err(|_| SynthesisError)?,
            );
        }
        Provider::ElevenLabs => {
            let key = req
                .credential
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or(SynthesisError)?;
            headers.insert(
                "xi-api-key",
                HeaderValue::from_str(key).map_err(|_| SynthesisError)?,
            );
            headers.insert(ACCEPT, HeaderValue::from_static("audio/mpeg"));
        }
        Provider::Voicevox => {}
    }
    Ok(headers)
}
fn request(url: Url, headers: HeaderMap, body: Vec<u8>, timeout: Duration) -> HttpRequest {
    HttpRequest {
        method: Method::POST,
        url: url.into(),
        headers,
        body: Bytes::from(body),
        timeout: Some(timeout),
    }
}
async fn send(
    req: HttpRequest,
    limit: u64,
    attempts: u8,
    deadline: Instant,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<crate::driver::httpturn::BufferedHttpResponse, SynthesisError> {
    for attempt in 0..attempts {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or(SynthesisError)?;
        let mut current = req.clone();
        current.timeout = Some(remaining);
        let result = tokio::select! { biased; () = cancel.cancelled() => return Err(SynthesisError), result = tokio::time::timeout(remaining, transport.send_buffered(current, limit, cancel)) => result.map_err(|_| SynthesisError)? };
        let retry_delay = match result {
            Ok(response) if (200..300).contains(&response.status) => return Ok(response),
            Ok(response)
                if response.status == 429 || response.status >= 500 && response.status <= 599 =>
            {
                noko_httpx::parse_retry_after(
                    &response.headers,
                    clock.now(),
                    Duration::from_secs(60),
                    noko_httpx::RetryAfterAbove::ClampAbove,
                )
            }
            Err(TransportFailure::Transport {
                bytes_written: false,
                ..
            }) => None,
            _ => return Err(SynthesisError),
        };
        if attempt + 1 == attempts {
            return Err(SynthesisError);
        }
        let delay = retry_delay.unwrap_or(Duration::from_secs(1_u64 << attempt.min(6)));
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or(SynthesisError)?;
        if delay >= remaining {
            return Err(SynthesisError);
        }
        tokio::select! { biased; () = cancel.cancelled() => return Err(SynthesisError), () = clock.sleep(delay) => {} }
    }
    Err(SynthesisError)
}

/// Synthesize audio with bounded response sizes, an overall deadline and no redirects.
pub async fn synthesize(
    req: &SynthesisRequest,
    transport: &dyn StreamingHttpTransport,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, SynthesisError> {
    if req.timeout.is_zero()
        || !(1..=8).contains(&req.max_attempts)
        || req.text.is_empty()
        || req.text.len() > 10_000
        || cancel.is_cancelled()
    {
        return Err(SynthesisError);
    }
    let deadline = Instant::now()
        .checked_add(req.timeout)
        .ok_or(SynthesisError)?;
    let mut headers = headers(req)?;
    let (url, body) = match req.provider {
        Provider::OpenAi => {
            if req.text.chars().count() > 4096
                || !["mp3", "opus", "aac", "flac", "wav"].contains(&req.format.as_str())
            {
                return Err(SynthesisError);
            }
            let mut body = serde_json::json!({"model": req.model.as_deref().unwrap_or("gpt-4o-mini-tts"), "voice": req.voice.as_deref().unwrap_or("alloy"), "input": req.text, "response_format": req.format});
            if let Some(instructions) = &req.instructions {
                body["instructions"] = instructions.as_str().into();
            }
            body.sort_all_objects();
            (
                endpoint(&req.base_url, &["audio", "speech"])?,
                serde_json::to_vec(&body).map_err(|_| SynthesisError)?,
            )
        }
        Provider::ElevenLabs => {
            if req.text.chars().count() > 5000 || req.format != "mp3" {
                return Err(SynthesisError);
            }
            let voice = req
                .voice
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or(SynthesisError)?;
            let mut url = endpoint(&req.base_url, &["v1", "text-to-speech", voice])?;
            url.query_pairs_mut()
                .append_pair("output_format", "mp3_44100_128");
            let mut body = serde_json::json!({"text": req.text, "model_id": req.model.as_deref().unwrap_or("eleven_multilingual_v2")});
            if let Some(language) = &req.language {
                body["language_code"] = language.as_str().into();
            }
            body.sort_all_objects();
            (url, serde_json::to_vec(&body).map_err(|_| SynthesisError)?)
        }
        Provider::Voicevox => {
            if req.format != "wav" || req.speaker > 100_000 {
                return Err(SynthesisError);
            }
            let mut query = endpoint(&req.base_url, &["audio_query"])?;
            query
                .query_pairs_mut()
                .append_pair("text", &req.text)
                .append_pair("speaker", &req.speaker.to_string());
            let response = send(
                request(query, HeaderMap::new(), Vec::new(), req.timeout),
                1_048_576,
                req.max_attempts,
                deadline,
                transport,
                clock,
                cancel,
            )
            .await?;
            if !serde_json::from_slice::<serde_json::Value>(&response.body)
                .map_err(|_| SynthesisError)?
                .is_object()
            {
                return Err(SynthesisError);
            }
            let mut url = endpoint(&req.base_url, &["synthesis"])?;
            url.query_pairs_mut()
                .append_pair("speaker", &req.speaker.to_string());
            headers.insert(ACCEPT, HeaderValue::from_static("audio/wav"));
            (url, response.body)
        }
    };
    let response = send(
        request(url, headers, body, req.timeout),
        25_000_000,
        req.max_attempts,
        deadline,
        transport,
        clock,
        cancel,
    )
    .await?;
    let content_type = response
        .headers
        .get(CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .split(';')
        .next()
        .unwrap_or("")
        .trim();
    let valid = match req.format.as_str() {
        "mp3" => matches!(content_type, "audio/mpeg" | "audio/mp3"),
        "wav" => matches!(content_type, "audio/wav" | "audio/x-wav" | "audio/wave"),
        "opus" => matches!(content_type, "audio/opus" | "audio/ogg"),
        "aac" => content_type == "audio/aac",
        "flac" => matches!(content_type, "audio/flac" | "audio/x-flac"),
        _ => false,
    };
    if !valid || response.body.is_empty() || cancel.is_cancelled() {
        return Err(SynthesisError);
    }
    Ok(response.body)
}
