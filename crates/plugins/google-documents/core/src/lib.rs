#![forbid(unsafe_code)]
//! Shared policy types for Google Docs, Sheets, and Drive.

pub mod catalog;

use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DocProduct {
    Docs,
    Sheets,
    Drive,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DocRole {
    Reader,
    Writer,
}

/// The single least-privilege OAuth scope for this binary's product and role.
#[must_use]
pub const fn scope(product: DocProduct, role: DocRole) -> &'static str {
    match (product, role) {
        (DocProduct::Docs, DocRole::Reader) => "https://www.googleapis.com/auth/documents.readonly",
        (DocProduct::Docs, DocRole::Writer) => "https://www.googleapis.com/auth/documents",
        (DocProduct::Sheets, DocRole::Reader) => {
            "https://www.googleapis.com/auth/spreadsheets.readonly"
        }
        (DocProduct::Sheets, DocRole::Writer) => "https://www.googleapis.com/auth/spreadsheets",
        (DocProduct::Drive, DocRole::Reader) => "https://www.googleapis.com/auth/drive.readonly",
        (DocProduct::Drive, DocRole::Writer) => "https://www.googleapis.com/auth/drive.file",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorCode {
    ForbiddenCommand,
    InvalidInput,
    AuthRequired,
    GrantInspectionFailed,
    ScopeMismatch,
    InputTooLarge,
    TransportFailure,
    ProviderError,
    ProviderResponseInvalid,
    ResponseLimitExceeded,
    TransferLimitExceeded,
    StaleRemoteState,
    OutcomeUnknown,
    UnsupportedDocument,
}

impl ErrorCode {
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InvalidInput => "INVALID_ARGUMENT",
            Self::ForbiddenCommand => "FORBIDDEN_COMMAND",
            Self::AuthRequired => "AUTH_REQUIRED",
            Self::GrantInspectionFailed => "GRANT_INSPECTION_FAILED",
            Self::ScopeMismatch => "SCOPE_MISMATCH",
            Self::InputTooLarge => "INPUT_TOO_LARGE",
            Self::TransportFailure => "TRANSPORT_FAILURE",
            Self::ProviderError => "PROVIDER_ERROR",
            Self::ProviderResponseInvalid => "PROVIDER_RESPONSE_INVALID",
            Self::ResponseLimitExceeded => "RESPONSE_LIMIT_EXCEEDED",
            Self::TransferLimitExceeded => "TRANSFER_LIMIT_EXCEEDED",
            Self::StaleRemoteState => "STALE_REMOTE_STATE",
            Self::OutcomeUnknown => "OUTCOME_UNKNOWN",
            Self::UnsupportedDocument => "UNSUPPORTED_DOCUMENT",
        }
    }

    #[must_use]
    pub const fn exit_code(self) -> i32 {
        match self {
            Self::ForbiddenCommand
            | Self::InvalidInput
            | Self::InputTooLarge
            | Self::UnsupportedDocument => 2,
            Self::StaleRemoteState => 3,
            Self::AuthRequired | Self::GrantInspectionFailed | Self::ScopeMismatch => 4,
            Self::TransportFailure
            | Self::ProviderError
            | Self::ProviderResponseInvalid
            | Self::ResponseLimitExceeded
            | Self::TransferLimitExceeded
            | Self::OutcomeUnknown => 5,
        }
    }
}

/// Construct the transport with redirect following disabled.
#[must_use]
pub fn transport(limits: InlineLimits) -> noko_httpx::HttpxClient {
    noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
        timeout: Some(std::time::Duration::from_secs_f64(
            InlineLimits::new(
                limits.timeout_seconds,
                limits.concurrency,
                limits.queue,
                limits.response_bytes,
            )
            .timeout_seconds,
        )),
        redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
        ..Default::default()
    })
}

/// Classify a failed mutation without ever retrying it.
#[must_use]
pub fn mutation_failure(failure: &noko_httpx::DispatchFailure) -> ErrorCode {
    if failure.not_dispatched() {
        ErrorCode::ProviderError
    } else {
        ErrorCode::OutcomeUnknown
    }
}

/// Credential selection uses the SDK's pinned private storage and legacy migration.
pub use noko_google_auth::storage::{FsafePrivateStorage, ProviderSelection, select_provider};

pub const MAX_JSON_DEPTH: usize = 128;
pub const MAX_JSON_NODES: usize = 16_384;

/// Reject oversized JSON trees before a provider request is made.
pub fn validate_json(value: &Value) -> Result<(), ErrorCode> {
    let mut pending = vec![(value, 1_usize)];
    let mut count = 0_usize;
    while let Some((node, depth)) = pending.pop() {
        count += 1;
        if count > MAX_JSON_NODES || depth > MAX_JSON_DEPTH {
            return Err(ErrorCode::InvalidInput);
        }
        match node {
            Value::Array(items) => pending.extend(items.iter().map(|v| (v, depth + 1))),
            Value::Object(items) => pending.extend(items.values().map(|v| (v, depth + 1))),
            _ => {}
        }
    }
    Ok(())
}

/// Resource ceilings for inline execution. Values are clamped on construction.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct InlineLimits {
    pub timeout_seconds: f64,
    pub concurrency: usize,
    pub queue: usize,
    pub response_bytes: usize,
}

impl InlineLimits {
    #[must_use]
    pub fn new(
        timeout_seconds: f64,
        concurrency: usize,
        queue: usize,
        response_bytes: usize,
    ) -> Self {
        Self {
            timeout_seconds: if timeout_seconds.is_finite() {
                timeout_seconds.clamp(0.01, 600.0)
            } else {
                30.0
            },
            concurrency: concurrency.clamp(1, 64),
            queue: queue.min(256),
            response_bytes: response_bytes.clamp(1024 * 1024, 64 * 1024 * 1024),
        }
    }
}

impl Default for InlineLimits {
    fn default() -> Self {
        Self::new(30.0, 1, 256, 8 * 1024 * 1024)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scopes_are_product_and_role_specific() {
        assert!(scope(DocProduct::Docs, DocRole::Reader).ends_with("documents.readonly"));
        assert!(scope(DocProduct::Sheets, DocRole::Writer).ends_with("spreadsheets"));
        assert!(scope(DocProduct::Drive, DocRole::Writer).ends_with("drive.file"));
    }

    #[test]
    fn json_limits_are_enforced() {
        let mut value = Value::Null;
        for _ in 0..127 {
            value = Value::Array(vec![value]);
        }
        assert_eq!(validate_json(&value), Ok(()));
        value = Value::Array(vec![value]);
        assert_eq!(validate_json(&value), Err(ErrorCode::InvalidInput));
        let many = Value::Array(vec![Value::Null; MAX_JSON_NODES]);
        assert_eq!(validate_json(&many), Err(ErrorCode::InvalidInput));
    }

    #[test]
    fn mutation_failure_requires_positive_evidence_before_dispatch() {
        let mut tracker = noko_httpx::DispatchTracker {
            observer_attached: true,
            ..Default::default()
        };
        tracker.step(noko_httpx::Event::DnsDone(false));
        assert_eq!(
            mutation_failure(&tracker.classify(None, None)),
            ErrorCode::ProviderError
        );
        tracker.step(noko_httpx::Event::ConnHandedOver(false));
        assert_eq!(
            mutation_failure(&tracker.classify(None, None)),
            ErrorCode::OutcomeUnknown
        );
    }

    #[test]
    fn limits_clamp_untrusted_values() {
        let limits = InlineLimits::new(f64::NAN, 0, usize::MAX, usize::MAX);
        assert_eq!(limits.timeout_seconds, 30.0);
        assert_eq!(limits.concurrency, 1);
        assert_eq!(limits.queue, 256);
        assert_eq!(limits.response_bytes, 64 * 1024 * 1024);
    }
}
