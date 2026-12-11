#![forbid(unsafe_code)]
//! Common types for the Webhooky plugin.

mod canonical;
pub use canonical::canonical_json;

use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fmt, time::Duration};
use zeroize::Zeroizing;

/// Connection configuration. Credentials are never displayed by debug formatting.
#[derive(Clone)]
pub struct Config {
    pub base_url: String,
    pub api_key: Zeroizing<String>,
    pub api_secret: Zeroizing<String>,
    pub timeout: Duration,
    pub extra_headers: BTreeMap<String, String>,
    pub user_agent: String,
}
impl Config {
    #[must_use]
    pub fn new(base_url: String, api_key: String, api_secret: String) -> Self {
        Self {
            base_url,
            api_key: Zeroizing::new(api_key),
            api_secret: Zeroizing::new(api_secret),
            timeout: Duration::from_secs(30),
            extra_headers: BTreeMap::new(),
            user_agent: format!("noko-webhooky/{}", env!("CARGO_PKG_VERSION")),
        }
    }
}
impl fmt::Debug for Config {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Config")
            .field("base_url", &self.base_url)
            .field("api_key", &"[REDACTED]")
            .field("api_secret", &"[REDACTED]")
            .field("timeout", &self.timeout)
            .field("extra_headers", &"[REDACTED]")
            .field("user_agent", &self.user_agent)
            .finish()
    }
}
impl fmt::Display for Config {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Webhooky configuration (credentials redacted)")
    }
}

#[derive(Debug, Clone)]
pub struct StreamOptions {
    pub reconnect: bool,
    pub initial_backoff: Duration,
    pub max_backoff: Duration,
    pub query_credentials: bool,
    pub max_records: Option<usize>,
}
impl Default for StreamOptions {
    fn default() -> Self {
        Self {
            reconnect: true,
            initial_backoff: Duration::from_millis(500),
            max_backoff: Duration::from_secs(30),
            query_credentials: false,
            max_records: None,
        }
    }
}

/// A relay record preserving the payload's exact JSON representation.
#[derive(Debug, Serialize, Deserialize)]
pub struct Record {
    pub t: i64,
    pub fetched: bool,
    pub payload: Box<serde_json::value::RawValue>,
}

#[derive(Debug, thiserror::Error)]
pub enum WebhookyError {
    #[error("stream closed by server policy")]
    StreamClosedByServer,
    #[error("transport error: {0}")]
    Transport(String),
    #[error("invalid configuration: {0}")]
    InvalidConfig(String),
    /// Unsafe output is suppressed; the Webhooky CLI exits with status 2.
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
    #[error("WebSocket frame exceeds the size limit")]
    FrameTooLarge,
}
impl WebhookyError {
    #[must_use]
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::StreamClosedByServer | Self::Redaction(_))
    }
}
#[must_use]
pub fn reconnect_backoff(attempt: u32, initial_ms: u64, max_ms: u64) -> u64 {
    initial_ms
        .saturating_mul(1_u64 << attempt.saturating_sub(1).min(20))
        .min(max_ms)
}
/// Compute a source-scoped digest with unambiguous timestamp and payload framing.
#[must_use]
pub fn dedupe_key(source_id: &str, t: i64, canonical_payload: &str) -> String {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    context.update(t.to_string().as_bytes());
    context.update(b".");
    context.update(canonical_payload.as_bytes());
    let digest = context.finish();
    let mut hex = String::with_capacity(64);
    use fmt::Write;
    for byte in digest.as_ref() {
        let _ = write!(hex, "{byte:02x}");
    }
    format!("{source_id}:{hex}")
}
#[derive(Debug, PartialEq, Eq)]
pub enum RelayIngestResult {
    DroppedFetched,
    Accepted(String),
}
#[must_use]
pub fn ingest_relay_record(
    source_id: &str,
    record: &Record,
    include_fetched: bool,
) -> RelayIngestResult {
    if record.fetched && !include_fetched {
        RelayIngestResult::DroppedFetched
    } else {
        RelayIngestResult::Accepted(dedupe_key(
            source_id,
            record.t,
            &canonical::canonical_json(&record.payload),
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    proptest! {
        #[test]
        fn backoff_is_bounded_and_monotone(a in 0u32..200, b in 0u32..200, initial in any::<u64>(), max in any::<u64>()) {
            let lo = a.min(b); let hi = a.max(b);
            prop_assert!(reconnect_backoff(lo, initial, max) <= reconnect_backoff(hi, initial, max));
            prop_assert!(reconnect_backoff(hi, initial, max) <= max);
        }
    }
    #[test]
    fn fetched_and_raw_payload() {
        let record: Record =
            serde_json::from_str(r#"{"t":1,"fetched":true,"payload":{"n":9007199254740993}}"#)
                .unwrap();
        assert_eq!(record.payload.get(), r#"{"n":9007199254740993}"#);
        assert_eq!(
            ingest_relay_record("source", &record, false),
            RelayIngestResult::DroppedFetched
        );
    }
    #[test]
    fn relay_deduplicates_canonical_json_without_narrowing_numbers() {
        let a: Record = serde_json::from_str(r#"{"t":7,"fetched":false,"payload":{"z":[{"b":2,"a":"x"}],"n":123456789012345678901234567890}}"#).unwrap();
        let b: Record = serde_json::from_str(r#"{"t":7,"fetched":false,"payload": { "n":123456789012345678901234567890, "z": [ {"a":"\u0078", "b":2} ] }}"#).unwrap();
        let c: Record = serde_json::from_str(r#"{"t":7,"fetched":false,"payload":{"n":123456789012345678901234567891,"z":[{"a":"x","b":2}]}}"#).unwrap();
        assert_eq!(
            ingest_relay_record("s", &a, false),
            ingest_relay_record("s", &b, false)
        );
        assert_ne!(
            ingest_relay_record("s", &a, false),
            ingest_relay_record("s", &c, false)
        );
        assert!(a.payload.get().contains("123456789012345678901234567890"));
    }
    #[test]
    fn debug_does_not_expose_credentials() {
        let cfg = Config::new(
            "https://example.test".into(),
            "key-secret".into(),
            "password-secret".into(),
        );
        assert!(!format!("{cfg:?} {cfg}").contains("key-secret"));
        assert!(!format!("{cfg:?} {cfg}").contains("password-secret"));
    }
}
