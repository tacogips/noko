//! Response-completion-aware Analytics failure classification.
use noko_httpx::Outcome;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ResponseCompletion {
    Complete,
    IncompleteSinkIo,
    IncompleteCancelled,
    IncompleteBodyIo,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FailureCode {
    TransportFailed,
    FileOperationFailed,
    AuthenticationFailed,
    RefreshAndResend,
    ProviderRejected,
    RateLimited,
    UpstreamUnavailable,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct FailureResult {
    pub code: FailureCode,
    pub outcome_unknown: bool,
    pub resend: bool,
}

/// Classifies a failed operation without treating response headers as completion.
#[must_use]
pub fn analytics_map_failure(
    is_get: bool,
    did_refresh: bool,
    dispatch_outcome: Outcome,
    http_status: Option<u16>,
    response_state: ResponseCompletion,
) -> FailureResult {
    let (code, unknown, resend) = match http_status {
        None => (
            FailureCode::TransportFailed,
            dispatch_outcome != Outcome::NotDispatched,
            false,
        ),
        Some(401) if !did_refresh => (FailureCode::RefreshAndResend, false, true),
        Some(401) => (FailureCode::AuthenticationFailed, false, false),
        Some(200..=299) => match response_state {
            ResponseCompletion::Complete => (FailureCode::ProviderRejected, false, false),
            ResponseCompletion::IncompleteSinkIo => (FailureCode::FileOperationFailed, true, false),
            ResponseCompletion::IncompleteCancelled | ResponseCompletion::IncompleteBodyIo => {
                (FailureCode::TransportFailed, true, false)
            }
        },
        Some(400 | 403 | 404 | 409 | 422) => (FailureCode::ProviderRejected, false, false),
        Some(429) => (FailureCode::RateLimited, true, false),
        Some(500..=599) => (FailureCode::UpstreamUnavailable, true, false),
        Some(_) => (FailureCode::ProviderRejected, true, false),
    };
    FailureResult {
        code,
        outcome_unknown: !is_get && unknown,
        resend,
    }
}

impl FailureResult {
    /// Advise manual state inspection before repeating an uncertain mutation.
    #[must_use]
    pub const fn recovery(self) -> Option<&'static str> {
        if self.outcome_unknown {
            Some(
                "The request was not automatically retried. Confirm the current state in the Google Analytics or Tag Manager console before retrying.",
            )
        } else {
            None
        }
    }
}
