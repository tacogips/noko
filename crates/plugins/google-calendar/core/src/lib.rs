#![forbid(unsafe_code)]

//! Calendar authorization and conservative mutation retry decisions.

use noko_httpx::{DispatchTracker, ErrInfo, Stage};

mod graphql;
pub use graphql::root_field;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CalendarMode {
    Reader,
    Writer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenUse {
    Read,
    Write,
}

/// Classify the HTTP method before considering a caller's access hint.
pub fn raw_api_token_use(method: &str, access: &str) -> Option<TokenUse> {
    if !matches!(access, "auto" | "read" | "write") {
        return None;
    }
    Some(if method == "GET" && access != "write" {
        TokenUse::Read
    } else {
        TokenUse::Write
    })
}

pub fn authorize_raw(mode: CalendarMode, method: &str, access: &str) -> bool {
    match raw_api_token_use(method, access) {
        Some(TokenUse::Read) => true,
        Some(TokenUse::Write) => mode == CalendarMode::Writer,
        None => false,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cause {
    NoSuchHost,
    DnsTemporary,
    NetworkUnreachable,
    ConnectionRefused,
    Other,
    Timeout,
    Canceled,
    Reset,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryDecision {
    Retry,
    OutcomeUnknown,
    AuthError,
    EventNotFound,
    SyncTokenExpired,
    ProviderError,
}

/// Classify a mutation failure using the tracker, never a guessed dispatch state.
pub fn cal_write_retry(
    tracker: &DispatchTracker,
    status: Option<u16>,
    err: Option<ErrInfo>,
    cause: Cause,
    response_body: &[u8],
    retry_after_seconds: Option<u64>,
    retry_counts: (u8, u8),
) -> RetryDecision {
    let (retries, max_retries) = retry_counts;
    let can_retry = retries < max_retries.min(5) && retry_after_seconds.unwrap_or(0) <= 60;
    if let Some(code) = status {
        return match code {
            429 | 403 if (code == 429 || all_rate_limited(response_body)) && can_retry => {
                RetryDecision::Retry
            }
            500..=599 => RetryDecision::OutcomeUnknown,
            401 | 403 => RetryDecision::AuthError,
            404 => RetryDecision::EventNotFound,
            410 => RetryDecision::SyncTokenExpired,
            _ => RetryDecision::ProviderError,
        };
    }
    let failure = tracker.classify(None, err);
    let proven = tracker.observer_attached
        && tracker.pre_handoff_failure_observed
        && !tracker.ever_handed_over
        && failure.not_dispatched();
    let permitted = matches!(
        (failure.stage, cause),
        (
            Stage::Dns,
            Cause::NoSuchHost | Cause::DnsTemporary | Cause::NetworkUnreachable | Cause::Other
        ) | (
            Stage::Connect,
            Cause::ConnectionRefused | Cause::NetworkUnreachable
        )
    );
    if proven && permitted && can_retry {
        RetryDecision::Retry
    } else {
        RetryDecision::OutcomeUnknown
    }
}

fn all_rate_limited(body: &[u8]) -> bool {
    if body.len() > 65_536 {
        return false;
    }
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(body) else {
        return false;
    };
    let Some(errors) = value
        .pointer("/error/errors")
        .and_then(serde_json::Value::as_array)
    else {
        return false;
    };
    (1..=16).contains(&errors.len())
        && errors.iter().all(|item| {
            matches!(
                item.get("reason").and_then(serde_json::Value::as_str),
                Some("rateLimitExceeded" | "userRateLimitExceeded")
            )
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_httpx::Event;

    #[test]
    fn method_precedes_access() {
        assert!(!authorize_raw(CalendarMode::Reader, "POST", "read"));
        assert!(!authorize_raw(CalendarMode::Reader, "GET", "write"));
        assert!(authorize_raw(CalendarMode::Reader, "GET", "auto"));
    }

    #[test]
    fn positive_evidence_and_terminal_causes() {
        let mut tracker = DispatchTracker {
            observer_attached: true,
            ..Default::default()
        };
        tracker.step(Event::DnsDone(false));
        let decision = |tracker: &DispatchTracker, cause| {
            cal_write_retry(tracker, None, None, cause, b"", None, (0, 3))
        };
        assert_eq!(decision(&tracker, Cause::NoSuchHost), RetryDecision::Retry);
        for cause in [Cause::Timeout, Cause::Canceled, Cause::Reset] {
            assert_eq!(decision(&tracker, cause), RetryDecision::OutcomeUnknown);
        }
        tracker.observer_attached = false;
        assert_eq!(
            decision(&tracker, Cause::Other),
            RetryDecision::OutcomeUnknown
        );
    }

    #[test]
    fn status_takes_precedence() {
        let tracker = DispatchTracker::default();
        let decision = |status, retry_after| {
            cal_write_retry(
                &tracker,
                Some(status),
                None,
                Cause::Other,
                b"",
                retry_after,
                (0, 3),
            )
        };
        assert_eq!(decision(429, Some(10)), RetryDecision::Retry);
        assert_eq!(decision(429, Some(61)), RetryDecision::ProviderError);
        assert_eq!(decision(500, None), RetryDecision::OutcomeUnknown);
        assert_eq!(decision(410, None), RetryDecision::SyncTokenExpired);
    }

    #[test]
    fn rate_limit_body_is_bounded_and_unambiguous() {
        assert!(all_rate_limited(
            br#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#
        ));
        assert!(!all_rate_limited(br#"{"error":{"errors":[]}}"#));
        assert!(!all_rate_limited(
            br#"{"error":{"errors":[{"reason":"rateLimitExceeded"},{"reason":"forbidden"}]}}"#
        ));
        assert!(!all_rate_limited(&vec![b' '; 65_537]));
    }
}
