#![forbid(unsafe_code)]

pub mod auth;
pub mod executor;
pub mod file_sink;
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
pub use executor::HttpExecutor;
pub mod graphql;
pub mod reconciliation;
pub mod transport;

use std::fmt;
use zeroize::Zeroizing;

/// Internal marker used to suppress output after response redaction fails.
pub const REDACTION_FAILURE_MARKER: &str = "Wrike response redaction failed";

/// Executes a named capability with its JSON arguments.
pub trait Executor {
    type Error;
    /// Classifies a response that cannot be safely redacted.
    fn is_redaction_failure(_error: &Self::Error) -> bool {
        false
    }
    fn execute(
        &self,
        capability_id: &str,
        args: serde_json::Value,
    ) -> Result<serde_json::Value, Self::Error>;
}

/// Permission level of a capability.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub enum Tier {
    Reader,
    Writer,
    Admin,
}

/// Returns the most severe exit code, or zero for no errors.
pub fn highest_severity(codes: &[u8]) -> u8 {
    codes.iter().copied().max().unwrap_or(0)
}

/// A secret whose formatted representations never expose its contents.
pub struct Secret(Zeroizing<String>);
impl Secret {
    pub fn new(value: String) -> Self {
        Self(Zeroizing::new(value))
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
}
impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}
impl fmt::Display for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

/// Checked integer conversion failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("VALIDATION_ERROR: expected a representable integer")]
pub struct ValidationError;

/// Converts a JSON number to an integer without saturation or truncation.
pub fn checked_i64(value: &serde_json::Value) -> Result<i64, ValidationError> {
    if let Some(n) = value.as_i64() {
        return Ok(n);
    }
    if let Some(n) = value.as_u64() {
        return i64::try_from(n).map_err(|_| ValidationError);
    }
    let n = value.as_f64().ok_or(ValidationError)?;
    if n.is_finite() && n.fract() == 0.0 && n >= i64::MIN as f64 && n < 9_223_372_036_854_775_808.0
    {
        Ok(n as i64)
    } else {
        Err(ValidationError)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BindingKind {
    Path,
    Query,
    QueryList,
    QueryJSON,
    BodyJSON,
    BodyForm,
    Scope,
    Page,
    FilePath,
    DestinationPath,
    Container,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Definition {
    pub name: &'static str,
    pub tier: Tier,
}

#[derive(Default, Debug)]
pub struct Registry {
    definitions: Vec<Definition>,
}
impl Registry {
    pub fn register(&mut self, definition: Definition) -> Result<(), ValidationError> {
        if self
            .definitions
            .iter()
            .any(|item| item.name == definition.name)
        {
            return Err(ValidationError);
        }
        self.definitions.push(definition);
        Ok(())
    }
    pub fn get(&self, name: &str, tier: Tier) -> Option<&Definition> {
        self.definitions
            .iter()
            .find(|item| item.name == name && item.tier <= tier)
    }
}

const ALLOWED_HOSTS: &[&str] = &["www.wrike.com", "app-eu.wrike.com", "app-us2.wrike.com"];

/// Redirect decision. Cross-host requests must discard credentials and cookies.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RedirectDecision {
    Refuse,
    Follow,
    FollowWithoutCredentials,
}

pub fn redirect_decision(
    method: &http::Method,
    origin: &url::Url,
    target: &url::Url,
    hops: usize,
) -> RedirectDecision {
    let Some(host) = target.host_str() else {
        return RedirectDecision::Refuse;
    };
    if method != http::Method::GET
        || origin.scheme() != "https"
        || origin.port_or_known_default() != Some(443)
        || !origin.username().is_empty()
        || origin.password().is_some()
        || !origin
            .host_str()
            .is_some_and(|h| ALLOWED_HOSTS.contains(&h))
        || target.scheme() != "https"
        || target.port_or_known_default() != Some(443)
        || !target.username().is_empty()
        || target.password().is_some()
        || hops >= 10
        || !ALLOWED_HOSTS.contains(&host)
    {
        return RedirectDecision::Refuse;
    }
    if origin.scheme() == target.scheme()
        && origin.host_str() == Some(host)
        && origin.port_or_known_default() == target.port_or_known_default()
    {
        RedirectDecision::Follow
    } else {
        RedirectDecision::FollowWithoutCredentials
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RetryDecision {
    Retry,
    RefreshOnce,
    Stop,
    OutcomeUnknown,
}

/// Matches the formal policy: uncertain writes are never retried.
pub fn retry_decision(
    is_get: bool,
    did_refresh: bool,
    status: Option<u16>,
    attempt: usize,
    max_attempts: usize,
) -> RetryDecision {
    if status == Some(401) {
        return if did_refresh {
            RetryDecision::Stop
        } else {
            RetryDecision::RefreshOnce
        };
    }
    let transient = status.is_none_or(|s| s == 429 || (500..600).contains(&s));
    if !is_get {
        return if transient {
            RetryDecision::OutcomeUnknown
        } else {
            RetryDecision::Stop
        };
    }
    if transient && attempt.saturating_add(1) < max_attempts {
        RetryDecision::Retry
    } else {
        RetryDecision::Stop
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReconcileOutcome {
    Delivered,
    RemainUncertain,
    ConflictDuplicate,
}

pub fn reconcile_outbox(
    pages_scanned: usize,
    truncated: bool,
    repeated_cursor: bool,
    matches: usize,
) -> ReconcileOutcome {
    if truncated || repeated_cursor || pages_scanned > 10 {
        ReconcileOutcome::RemainUncertain
    } else if matches == 1 {
        ReconcileOutcome::Delivered
    } else if matches > 1 {
        ReconcileOutcome::ConflictDuplicate
    } else {
        ReconcileOutcome::RemainUncertain
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checked_conversion_rejects_out_of_range_and_fraction() {
        assert_eq!(checked_i64(&serde_json::json!(1e30)), Err(ValidationError));
        assert_eq!(checked_i64(&serde_json::json!(1.5)), Err(ValidationError));
        assert_eq!(checked_i64(&serde_json::json!(42.0)), Ok(42));
        assert_eq!(checked_i64(&serde_json::json!(i64::MAX)), Ok(i64::MAX));
    }
    #[test]
    fn secrets_are_redacted() {
        let secret = Secret::new("confidential".into());
        assert_eq!(format!("{secret:?} {secret}"), "[REDACTED] [REDACTED]");
    }
    #[test]
    fn redirects_obey_origin_and_method() {
        let a = url::Url::parse("https://www.wrike.com/api/v4").unwrap();
        let b = url::Url::parse("https://app-eu.wrike.com/api/v4").unwrap();
        let bad = url::Url::parse("https://www.wrike.com:8443/api/v4").unwrap();
        assert_eq!(
            redirect_decision(&http::Method::GET, &a, &b, 0),
            RedirectDecision::FollowWithoutCredentials
        );
        assert_eq!(
            redirect_decision(&http::Method::POST, &a, &b, 0),
            RedirectDecision::Refuse
        );
        assert_eq!(
            redirect_decision(&http::Method::GET, &a, &bad, 0),
            RedirectDecision::Refuse
        );
        assert_eq!(
            redirect_decision(&http::Method::GET, &bad, &a, 0),
            RedirectDecision::Refuse
        );
        let insecure = url::Url::parse("http://www.wrike.com/api/v4").unwrap();
        assert_eq!(
            redirect_decision(&http::Method::GET, &insecure, &a, 0),
            RedirectDecision::Refuse
        );
        assert_eq!(
            redirect_decision(&http::Method::GET, &a, &a, 0),
            RedirectDecision::Follow
        );
    }
    #[test]
    fn uncertain_writes_never_become_delivered_without_complete_unique_match() {
        assert_eq!(
            reconcile_outbox(10, true, false, 1),
            ReconcileOutcome::RemainUncertain
        );
        assert_eq!(
            reconcile_outbox(2, false, true, 1),
            ReconcileOutcome::RemainUncertain
        );
        assert_eq!(
            reconcile_outbox(1, false, false, 2),
            ReconcileOutcome::ConflictDuplicate
        );
        assert_eq!(
            reconcile_outbox(1, false, false, 1),
            ReconcileOutcome::Delivered
        );
        assert_eq!(
            retry_decision(false, true, Some(500), 0, 3),
            RetryDecision::OutcomeUnknown
        );
        assert_eq!(
            retry_decision(true, true, Some(401), 0, 3),
            RetryDecision::Stop
        );
        assert_eq!(highest_severity(&[]), 0);
        assert_eq!(highest_severity(&[2, 6, 3]), 6);
    }
}
