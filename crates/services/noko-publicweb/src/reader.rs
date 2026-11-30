//! HTTP-first reader with an explicitly mediated browser fallback.
use crate::{
    browser::{BrowserBridge, BrowserError, GuardedFetch, Mediator},
    parser::{self, ParseError, WebDocument},
    transport::{FetchBudget, FetchError, FetchOptions},
};
use std::{collections::BTreeMap, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

const MIN_HTTP_FETCH_TIMEOUT: Duration = Duration::from_millis(1);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReaderMode {
    Auto,
    Http,
    Browser,
}

/// Per-read options, with P5 defaults.
pub struct PublicWebRequest {
    pub url: Url,
    pub mode: ReaderMode,
    pub timeout: Duration,
    pub max_bytes: usize,
    pub min_text_chars: usize,
    pub wait: Duration,
    pub max_text_chars: usize,
    pub blocked_hosts: Vec<String>,
    pub allowed_url_pattern: Option<String>,
}
impl PublicWebRequest {
    pub fn new(url: Url) -> Self {
        Self {
            url,
            mode: ReaderMode::Auto,
            timeout: Duration::from_secs(20),
            max_bytes: 2_000_000,
            min_text_chars: 400,
            wait: Duration::from_millis(1500),
            max_text_chars: 20_000,
            blocked_hosts: Vec::new(),
            allowed_url_pattern: None,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReaderError {
    InvalidOptions,
    Fetch(FetchError),
    Parse(ParseError),
    Browser(BrowserError),
    Deadline,
}

/// Read through the guarded fetch boundary and an injected offline bridge.
pub async fn read<F: GuardedFetch + Sync, B: BrowserBridge>(
    fetcher: &F,
    bridge: &B,
    request: &PublicWebRequest,
    cancel: &CancellationToken,
) -> Result<WebDocument, ReaderError> {
    if !(1..=8_000_000).contains(&request.max_bytes)
        || request.timeout < MIN_HTTP_FETCH_TIMEOUT
        || request.timeout > Duration::from_secs(120)
        || request.max_text_chars == 0
    {
        return Err(ReaderError::InvalidOptions);
    }
    let deadline = tokio::time::Instant::now() + request.timeout;
    let hosts: Vec<&str> = request.blocked_hosts.iter().map(String::as_str).collect();
    let child = cancel.child_token();
    let _guard = child.clone().drop_guard();
    if request.mode != ReaderMode::Browser {
        interruption(cancel, deadline)?;
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let options = http_fetch_options(request, &hosts, remaining);
        let mut budget = FetchBudget {
            requests_remaining: 4,
            bytes_remaining: 8_000_000,
        };
        let response = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(ReaderError::Fetch(FetchError::Cancelled)),
            () = tokio::time::sleep_until(deadline) => return Err(ReaderError::Deadline),
            response = fetcher.fetch(request.url.as_str(), &options, &child, &mut budget) => response.map_err(ReaderError::Fetch)?,
        };
        let parsed = parser::parse_html(&response.body);
        interruption(cancel, deadline)?;
        let mut document = parsed.map_err(ReaderError::Parse)?;
        if request.mode == ReaderMode::Http
            || document.text.chars().count() >= request.min_text_chars
        {
            document.text = document.text.chars().take(request.max_text_chars).collect();
            return Ok(document);
        }
    }
    interruption(cancel, deadline)?;
    let mut mediator = Mediator::with_deadline(
        fetcher,
        &hosts,
        request.allowed_url_pattern.as_deref(),
        deadline,
        &child,
    );
    let render = bridge.render(
        request.url.as_str(),
        request.wait,
        request.max_text_chars,
        &mut mediator,
    );
    tokio::pin!(render);
    let outcome = tokio::select! {
        biased;
        () = cancel.cancelled() => Err(ReaderError::Fetch(FetchError::Cancelled)),
        () = tokio::time::sleep_until(deadline) => Err(ReaderError::Deadline),
        result = &mut render => {
            let text = result.map_err(ReaderError::Browser)?;
            return Ok(WebDocument {
                text: text.chars().take(request.max_text_chars).collect(),
                metadata: BTreeMap::new(),
                publication_dates: Vec::new(),
            });
        }
    };
    child.cancel();
    // Allow the bridge's 500 ms stop grace and scheduling overhead. This is a
    // bounded opportunity to finish, not evidence that cleanup succeeded.
    let _ = tokio::time::timeout(Duration::from_secs(1), &mut render).await;
    outcome
}

fn http_fetch_options<'a>(
    request: &'a PublicWebRequest,
    hosts: &'a [&'a str],
    remaining: Duration,
) -> FetchOptions<'a> {
    FetchOptions {
        // The transport validates a one-millisecond minimum. The reader's
        // absolute deadline still limits how long this fetch may run.
        timeout: remaining.max(MIN_HTTP_FETCH_TIMEOUT),
        body_limit: request.max_bytes,
        blocked_hosts: hosts,
        allowed_url_pattern: request.allowed_url_pattern.as_deref(),
        ..FetchOptions::default()
    }
}

fn interruption(
    cancel: &CancellationToken,
    deadline: tokio::time::Instant,
) -> Result<(), ReaderError> {
    if cancel.is_cancelled() {
        Err(ReaderError::Fetch(FetchError::Cancelled))
    } else if tokio::time::Instant::now() >= deadline {
        Err(ReaderError::Deadline)
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn minimum_http_timeout_survives_option_handoff() {
        let mut request = PublicWebRequest::new("https://example.test/".parse().unwrap());
        request.timeout = Duration::from_millis(1);
        let remaining = request.timeout - Duration::from_micros(250);
        let options = http_fetch_options(&request, &[], remaining);
        assert_eq!(options.timeout, request.timeout);
    }
}
