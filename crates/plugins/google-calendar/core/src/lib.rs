#![forbid(unsafe_code)]

//! Calendar authorization and conservative mutation retry decisions.

use noko_httpx::{DispatchFailure, DispatchTracker, ErrInfo, Stage};

mod graphql;
pub use graphql::root_field;

/// Validate an API base, permitting plain HTTP only for literal loopback addresses.
#[doc(hidden)]
pub fn validate_base(input: &str) -> Option<url::Url> {
    let authority = input.split_once("://")?.1.split(['/', '?', '#']).next()?;
    if authority.contains(['@', '\\']) {
        return None;
    }
    let host = if let Some(rest) = authority.strip_prefix('[') {
        rest.split_once(']')?.0
    } else {
        authority.split(':').next()?
    };
    let loopback = host
        .parse::<std::net::IpAddr>()
        .is_ok_and(|ip| ip.is_loopback());
    let url = noko_httpx::validate_endpoint(input).ok()?;
    if (url.scheme() == "http" && !loopback) || url.cannot_be_a_base() {
        return None;
    }
    Some(url)
}
/// Validate the production Calendar endpoint against its pinned host.
pub fn validate_pinned_base(input: &str) -> Option<url::Url> {
    let url = validate_base(input)?;
    (url.scheme() == "https"
        && url.host_str() == Some("www.googleapis.com")
        && url.port().is_none())
    .then_some(url)
}

/// Validate a literal loopback endpoint for injected local test servers.
pub fn validate_loopback_base(input: &str) -> Option<url::Url> {
    let url = validate_base(input)?;
    let loopback = match url.host()? {
        url::Host::Ipv4(ip) => ip.is_loopback(),
        url::Host::Ipv6(ip) => ip.is_loopback(),
        url::Host::Domain(_) => false,
    };
    (url.scheme() == "http" && loopback).then_some(url)
}

/// Validate a Calendar freeBusy request before dispatch.
pub fn validate_free_busy(query: &serde_json::Value) -> bool {
    validate_free_busy_with_maximum(query, 366 * 24 * 60 * 60)
}

/// Apply a maximum interval in seconds using the same production validation path.
#[doc(hidden)]
pub fn validate_free_busy_with_maximum(query: &serde_json::Value, maximum: u64) -> bool {
    let Some(obj) = query.as_object() else {
        return false;
    };
    let time = |key: &str| {
        obj.get(key)
            .and_then(serde_json::Value::as_str)
            .and_then(|value| chrono::DateTime::parse_from_rfc3339(value).ok())
    };
    let (Some(min), Some(max)) = (time("timeMin"), time("timeMax")) else {
        return false;
    };
    let limit = i64::try_from(maximum)
        .ok()
        .and_then(chrono::Duration::try_seconds);
    if min >= max || limit.is_some_and(|limit| max.signed_duration_since(min) > limit) {
        return false;
    }
    let Some(items) = obj.get("items").and_then(serde_json::Value::as_array) else {
        return false;
    };
    if items.is_empty()
        || items.len() > 50
        || items.iter().any(|item| {
            item.get("id")
                .and_then(serde_json::Value::as_str)
                .is_none_or(str::is_empty)
        })
    {
        return false;
    }
    for (key, maximum) in [("groupExpansionMax", 100), ("calendarExpansionMax", 50)] {
        if obj
            .get(key)
            .is_some_and(|v| v.as_u64().is_none_or(|n| n == 0 || n > maximum))
        {
            return false;
        }
    }
    !obj.get("timeZone")
        .is_some_and(|v| v.as_str().is_none_or(str::is_empty))
}

/// Build a raw API endpoint while keeping it inside the configured API base.
pub fn raw_endpoint(base: &url::Url, path: &str) -> Option<url::Url> {
    let (path, query) = path
        .split_once('?')
        .map_or((path, None), |(p, q)| (p, Some(q)));
    let path = path.strip_prefix('/').unwrap_or(path);
    if path.is_empty()
        || path.contains(['%', '\\', '#'])
        || path
            .split('/')
            .any(|s| s.is_empty() || s == "." || s == "..")
    {
        return None;
    }
    let mut url = base.clone();
    url.path_segments_mut()
        .ok()?
        .pop_if_empty()
        .extend(path.split('/'));
    url.set_query(query);
    Some(url)
}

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
    cal_write_retry_failure(&tracker.classify(None, err), cause, retry_counts)
}

/// Classify a transport failure using positive dispatch evidence from the HTTP client.
pub fn cal_write_retry_failure(
    failure: &DispatchFailure,
    cause: Cause,
    (retries, max_retries): (u8, u8),
) -> RetryDecision {
    let permitted = failure.not_dispatched()
        && matches!(
            (failure.stage, cause),
            (
                Stage::Dns,
                Cause::NoSuchHost | Cause::DnsTemporary | Cause::NetworkUnreachable | Cause::Other
            ) | (
                Stage::Connect,
                Cause::ConnectionRefused | Cause::NetworkUnreachable
            )
        );
    if !permitted {
        RetryDecision::OutcomeUnknown
    } else if retries < max_retries.min(5) {
        RetryDecision::Retry
    } else {
        RetryDecision::ProviderError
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
    fn base_validation_enforces_shared_policy_and_literal_loopback() {
        for accepted in [
            "https://example.test/v3/",
            "http://127.0.0.1:8080/v3/",
            "http://[::1]/v3/",
        ] {
            assert!(validate_base(accepted).is_some(), "{accepted}");
        }
        for rejected in [
            "http://localhost",
            "http://2130706433",
            "https://@example.test",
            "https://user@example.test",
            "https://example.test?x=1",
            "https://example.test#x",
        ] {
            assert!(validate_base(rejected).is_none(), "{rejected}");
        }
    }

    #[test]
    fn calendar_base_requires_the_pinned_google_host() {
        assert!(validate_pinned_base("https://www.googleapis.com/calendar/v3/").is_some());
        for input in [
            "https://googleapis.com.evil/",
            "https://example.com/",
            "http://127.0.0.1/",
        ] {
            assert!(validate_pinned_base(input).is_none(), "{input}");
        }
    }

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
    fn classified_failures_stop_when_safe_retries_are_exhausted() {
        let mut tracker = DispatchTracker {
            observer_attached: true,
            ..Default::default()
        };
        tracker.step(Event::ConnectDone(false));
        let failure = tracker.classify(None, None);
        assert_eq!(
            cal_write_retry_failure(&failure, Cause::ConnectionRefused, (0, 2)),
            RetryDecision::Retry
        );
        assert_eq!(
            cal_write_retry_failure(&failure, Cause::ConnectionRefused, (2, 2)),
            RetryDecision::ProviderError
        );
        assert_eq!(
            cal_write_retry_failure(&failure, Cause::Timeout, (0, 2)),
            RetryDecision::OutcomeUnknown
        );
        tracker.step(Event::ConnHandedOver(false));
        assert_eq!(
            cal_write_retry_failure(
                &tracker.classify(None, None),
                Cause::ConnectionRefused,
                (0, 2)
            ),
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

#[cfg(test)]
mod free_busy_span_tests {
    use super::validate_free_busy;
    use serde_json::json;

    #[test]
    fn accepts_at_most_366_days_and_requires_positive_span() {
        let query = |end| json!({"timeMin": "2024-01-01T00:00:00Z", "timeMax": end, "items": [{"id": "primary"}]});
        assert!(validate_free_busy(&query("2025-01-01T00:00:00Z")));
        assert!(!validate_free_busy(&query("2025-01-01T00:00:01Z")));
        assert!(!validate_free_busy(&query("2024-01-01T00:00:00Z")));
        assert!(!validate_free_busy(&query("2023-12-31T23:59:59Z")));
    }
}
