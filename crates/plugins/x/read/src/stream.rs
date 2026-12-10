//! Incremental framing for the provider's newline-delimited event stream.

/// Splits events at byte-level LF delimiters without waiting for end of stream.
#[derive(Debug, Default)]
pub struct EventFramer {
    pending: Vec<u8>,
}

impl EventFramer {
    /// Returns complete event payloads from this chunk, retaining a partial frame.
    /// Empty lines are keep-alives and are not returned as events.
    pub fn push(&mut self, chunk: &[u8]) -> Vec<Vec<u8>> {
        let mut events = Vec::new();
        for &byte in chunk {
            if byte == b'\n' {
                if self.pending.last() == Some(&b'\r') {
                    self.pending.pop();
                }
                if !self.pending.is_empty() {
                    events.push(std::mem::take(&mut self.pending));
                }
            } else {
                self.pending.push(byte);
            }
        }
        events
    }
}

#[cfg(test)]
mod tests {
    use super::EventFramer;

    #[test]
    fn emits_crlf_and_lf_frames_incrementally() {
        let mut framer = EventFramer::default();
        assert!(framer.push(b"{\"a\":1}\r").is_empty());
        assert_eq!(
            framer.push(b"\n{\"b\":2}\npartial"),
            [b"{\"a\":1}".to_vec(), b"{\"b\":2}".to_vec()]
        );
        assert_eq!(framer.push(b"-end\n"), [b"partial-end".to_vec()]);
    }

    #[test]
    fn handles_split_utf8_and_keepalives_as_bytes() {
        let mut framer = EventFramer::default();
        assert!(framer.push(&[0xe3, 0x81]).is_empty());
        assert_eq!(
            framer.push(&[0x82, b'\n', b'\r', b'\n']),
            [vec![0xe3, 0x81, 0x82]]
        );
    }
}

use std::{sync::Arc, time::Duration};

use bytes::Bytes;
use http::{HeaderValue, Method, Request, StatusCode, header};
use http_body_util::BodyExt;
use noko_clock::{Clock, SystemClock};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, PublicIpGuard, RedirectPolicy};
use noko_plugin_x_core::env::Secret;
use tokio_util::sync::CancellationToken;

use crate::recent_search::execute::ApiOrigin;

/// Maximum size of a single stream event.
pub const MAX_EVENT_BYTES: usize = 1024 * 1024;

/// Maximum consecutive reconnect failures after a successful response.
pub const MAX_CONSECUTIVE_FAILURES: u32 = 5;

/// Longest wait between sending the request and receiving the response headers.
pub const DEFAULT_HEADER_TIMEOUT: Duration = Duration::from_secs(30);

/// The provider stream to request.
#[derive(Debug, Clone, Copy)]
pub enum StreamKind {
    /// Sampled public events.
    Sample,
    /// Events matching configured filtering rules.
    Filtered,
}

impl StreamKind {
    fn path(self) -> &'static str {
        match self {
            Self::Sample => "/2/tweets/sample/stream",
            Self::Filtered => "/2/tweets/search/stream",
        }
    }
}

/// A stream failure with no provider-supplied diagnostic text.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum StreamError {
    #[error("invalid stream authorization")]
    InvalidAuthorization,
    #[error("invalid stream request")]
    InvalidRequest,
    #[error("stream transport failed")]
    Transport,
    #[error("stream provider returned HTTP {0}")]
    ProviderStatus(StatusCode),
    #[error("stream event exceeds size limit")]
    EventTooLarge,
    #[error("stream event is not valid JSON")]
    InvalidEvent,
    #[error("stream output failed")]
    Output,
}

/// Delay before the next reconnect, capped at thirty seconds.
#[must_use]
pub fn reconnect_backoff(attempt: u32) -> Duration {
    Duration::from_secs((1_u64 << attempt.min(5)).min(30))
}

fn valid_origin(origin: &str) -> bool {
    let Some((_, rest)) = origin.split_once("://") else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    if authority.contains(['@', '\\']) {
        return false;
    }
    let raw_host = if let Some(ipv6) = authority.strip_prefix('[') {
        ipv6.split_once(']').map(|(host, _)| host)
    } else {
        authority.split(':').next()
    };
    let literal_loopback = raw_host
        .and_then(|host| host.parse::<std::net::IpAddr>().ok())
        .is_some_and(|ip| ip.is_loopback());
    let Ok(url) = noko_httpx::validate_endpoint(origin) else {
        return false;
    };
    (url.scheme() == "https" || (url.scheme() == "http" && literal_loopback))
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
        && url.path() == "/"
        && url.query().is_none()
        && url.fragment().is_none()
}

/// Executes a bounded, incremental authenticated event stream.
pub struct StreamExecutor {
    client: Arc<dyn HttpDoer>,
    clock: Arc<dyn Clock>,
    origin: String,
    header_timeout: Duration,
    max_consecutive_failures: u32,
}

impl StreamExecutor {
    /// Construct the standard X read transport with redirect and IP protections.
    #[must_use]
    pub fn new(origin: ApiOrigin) -> Self {
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ip_guard: Some(Arc::new(PublicIpGuard)),
            ..ClientOptions::default()
        });
        Self::with_client(origin.as_str().to_owned(), Arc::new(client))
    }

    /// Supply an HTTP transport and origin, for embedding or loopback tests.
    #[must_use]
    pub fn with_client(origin: String, client: Arc<dyn HttpDoer>) -> Self {
        Self {
            client,
            clock: Arc::new(SystemClock),
            origin,
            header_timeout: DEFAULT_HEADER_TIMEOUT,
            max_consecutive_failures: MAX_CONSECUTIVE_FAILURES,
        }
    }

    /// Supply the clock used for duration and reconnect waits.
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.clock = clock;
        self
    }

    /// Bound the wait from request to response headers on every connection attempt.
    #[must_use]
    pub fn with_header_timeout(mut self, timeout: Duration) -> Self {
        self.header_timeout = timeout;
        self
    }

    /// Limit consecutive reconnect failures, clamped to at least one.
    #[must_use]
    pub fn with_max_consecutive_failures(mut self, max: u32) -> Self {
        self.max_consecutive_failures = max.max(1);
        self
    }

    /// Emit complete JSON events immediately, until the event or time limit.
    pub async fn run(
        &self,
        kind: StreamKind,
        max_events: u32,
        duration: Duration,
        token: &Secret,
        mut emit: impl FnMut(&[u8]) -> std::io::Result<()>,
    ) -> Result<(), StreamError> {
        if !valid_origin(&self.origin)
            || !(1..=1000).contains(&max_events)
            || duration < Duration::from_secs(1)
            || duration > Duration::from_secs(86400)
        {
            return Err(StreamError::InvalidRequest);
        }
        let secret = token.expose();
        if secret.is_empty() || !secret.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(StreamError::InvalidAuthorization);
        }
        let value = zeroize::Zeroizing::new(format!("Bearer {secret}"));
        let mut authorization =
            HeaderValue::from_str(value.as_str()).map_err(|_| StreamError::InvalidAuthorization)?;
        authorization.set_sensitive(true);
        let cancel = CancellationToken::new();
        let _guard = cancel.clone().drop_guard();
        let work = async {
            let mut count = 0;
            let mut attempt = 0;
            let mut received_response = false;
            let mut consecutive_failures = 0;
            loop {
                let request = Request::builder()
                    .method(Method::GET)
                    .uri(format!("{}{}", self.origin, kind.path()))
                    .header(header::ACCEPT, "application/json")
                    .header(header::AUTHORIZATION, authorization.clone())
                    .body(Bytes::new())
                    .map_err(|_| StreamError::InvalidRequest)?;
                let attempt_result = tokio::select! {
                    result = self.client.execute(request, &cancel) => Some(result),
                    () = self.clock.sleep(self.header_timeout) => None,
                };
                match attempt_result {
                    None if !received_response => return Err(StreamError::Transport),
                    None => {
                        consecutive_failures += 1;
                        if consecutive_failures >= self.max_consecutive_failures {
                            return Err(StreamError::Transport);
                        }
                    }
                    Some(Ok(response)) => {
                        received_response = true;
                        // A successful connection ends the failure streak.
                        attempt = 0;
                        consecutive_failures = 0;
                        if !response.status().is_success() {
                            return Err(StreamError::ProviderStatus(response.status()));
                        }
                        let mut body = response.into_body();
                        let mut framer = EventFramer::default();
                        while let Some(frame) = body.frame().await {
                            let Ok(frame) = frame else { break };
                            let Ok(data) = frame.into_data() else {
                                continue;
                            };
                            for segment in data.split_inclusive(|byte| *byte == b'\n') {
                                // Include the optional CR in the bounded pending buffer.
                                if framer.pending.len().saturating_add(segment.len())
                                    > MAX_EVENT_BYTES + 2
                                {
                                    return Err(StreamError::EventTooLarge);
                                }
                                for event in framer.push(segment) {
                                    if event.len() > MAX_EVENT_BYTES {
                                        return Err(StreamError::EventTooLarge);
                                    }
                                    serde_json::from_slice::<serde_json::Value>(&event)
                                        .map_err(|_| StreamError::InvalidEvent)?;
                                    emit(&event).map_err(|_| StreamError::Output)?;
                                    count += 1;
                                    if count >= max_events {
                                        return Ok(());
                                    }
                                }
                            }
                        }
                    }
                    Some(Err(_)) if !received_response => return Err(StreamError::Transport),
                    Some(Err(_)) => {
                        consecutive_failures += 1;
                        if consecutive_failures >= self.max_consecutive_failures {
                            return Err(StreamError::Transport);
                        }
                    }
                }
                self.clock.sleep(reconnect_backoff(attempt)).await;
                attempt = attempt.saturating_add(1);
            }
        };
        tokio::select! {
            result = work => result,
            () = self.clock.sleep(duration) => Ok(()),
        }
    }
}

#[cfg(test)]
mod origin_tests {
    #[test]
    fn stream_origin_rejects_remote_http_and_userinfo() {
        for (origin, valid) in [
            ("https://api.x.com", true),
            ("http://127.0.0.1:1234", true),
            ("http://[::1]:1234", true),
            ("http://localhost:1234", false),
            ("http://example.com", false),
            ("http://127.0.0.1@evil.example", false),
            ("http://@127.0.0.1:1234", false),
            ("https://example.com/?token=value", false),
            ("https://example.com/#fragment", false),
            ("http://2130706433", false),
        ] {
            assert_eq!(super::valid_origin(origin), valid, "{origin}");
        }
    }
}
