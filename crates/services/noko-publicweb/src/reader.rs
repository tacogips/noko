//! HTTP-first reader with an explicitly mediated browser fallback.
use crate::{
    browser::{BrowserBridge, BrowserError, GuardedFetch, Mediator},
    parser::{self, ParseError, WebDocument},
    transport::{FetchBudget, FetchError, FetchOptions},
};
use std::{collections::BTreeMap, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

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
        || request.timeout < Duration::from_millis(1)
        || request.timeout > Duration::from_secs(120)
        || request.max_text_chars == 0
    {
        return Err(ReaderError::InvalidOptions);
    }
    let hosts: Vec<&str> = request.blocked_hosts.iter().map(String::as_str).collect();
    let action = async {
        if request.mode != ReaderMode::Browser {
            let options = FetchOptions {
                timeout: request.timeout,
                body_limit: request.max_bytes,
                blocked_hosts: &hosts,
                allowed_url_pattern: request.allowed_url_pattern.as_deref(),
                ..FetchOptions::default()
            };
            let mut budget = FetchBudget {
                requests_remaining: 4,
                bytes_remaining: 8_000_000,
            };
            let response = fetcher
                .fetch(request.url.as_str(), &options, cancel, &mut budget)
                .await
                .map_err(ReaderError::Fetch)?;
            let mut document = parser::parse_html(&response.body).map_err(ReaderError::Parse)?;
            if request.mode == ReaderMode::Http
                || document.text.chars().count() >= request.min_text_chars
            {
                document.text = document.text.chars().take(request.max_text_chars).collect();
                return Ok(document);
            }
        }
        let mut mediator = Mediator::new(
            fetcher,
            &hosts,
            request.allowed_url_pattern.as_deref(),
            request.timeout,
            cancel,
        );
        let text = bridge
            .render(
                request.url.as_str(),
                request.wait,
                request.max_text_chars,
                &mut mediator,
            )
            .await
            .map_err(ReaderError::Browser)?;
        Ok(WebDocument {
            text: text.chars().take(request.max_text_chars).collect(),
            metadata: BTreeMap::new(),
            publication_dates: Vec::new(),
        })
    };
    tokio::select! { biased; () = cancel.cancelled() => Err(ReaderError::Fetch(FetchError::Cancelled)), result = tokio::time::timeout(request.timeout, action) => result.map_err(|_| ReaderError::Deadline)? }
}
