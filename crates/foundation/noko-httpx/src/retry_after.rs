//! Retry-After response parsing.
use http::{HeaderMap, header::RETRY_AFTER};
use noko_clock::InstantUtc;
use std::time::Duration;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryAfterAbove {
    RejectAbove,
    ClampAbove,
}
pub fn parse_retry_after(
    headers: &HeaderMap,
    now: InstantUtc,
    max_delay: Duration,
    above: RetryAfterAbove,
) -> Option<Duration> {
    let value = headers.get(RETRY_AFTER)?.to_str().ok()?.trim();
    let delay = if !value.is_empty() && value.bytes().all(|b| b.is_ascii_digit()) {
        match value.parse() {
            Ok(seconds) => Duration::from_secs(seconds),
            Err(_) => {
                return match above {
                    RetryAfterAbove::RejectAbove => None,
                    RetryAfterAbove::ClampAbove => Some(max_delay),
                };
            }
        }
    } else {
        let date = chrono::DateTime::parse_from_rfc2822(value)
            .ok()?
            .with_timezone(&chrono::Utc);
        (date - now).to_std().unwrap_or(Duration::ZERO)
    };
    if delay > max_delay {
        match above {
            RetryAfterAbove::RejectAbove => None,
            RetryAfterAbove::ClampAbove => Some(max_delay),
        }
    } else {
        Some(delay)
    }
}
