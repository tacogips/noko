//! Evidence for a failed execution of reader transport requests.

use http::StatusCode;
use noko_clock::Clock;
use serde_json::Value;

use super::{ReadOutcome, RecentSearchError, ResourceKind, ResourceUsage, UserMemoryReport};

/// The reason an instrumented reader request stopped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryStopReason {
    /// The operation stopped before entering HTTP transport.
    NotStarted,
    /// The failure was not retryable.
    NonRetryable,
    /// The adapter did not retry because the workflow owns retries.
    RetryDisabled,
}

impl RetryStopReason {
    /// Stable diagnostic for structured reader output.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::NotStarted => "not-started",
            Self::NonRetryable => "non-retryable",
            Self::RetryDisabled => "retry-disabled",
        }
    }
}

/// Observed transport evidence for a failed request, with no provider text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryDiagnostics {
    pub request_attempts: u8,
    pub retry_attempts: u8,
    pub backoff_ms: u64,
    pub stop_reason: RetryStopReason,
    pub http_status: Option<StatusCode>,
    pub retryable: bool,
}

impl RetryDiagnostics {
    /// Record a known failure before HTTP transport entry.
    #[must_use]
    pub const fn not_started() -> Self {
        Self {
            request_attempts: 0,
            retry_attempts: 0,
            backoff_ms: 0,
            stop_reason: RetryStopReason::NotStarted,
            http_status: None,
            retryable: false,
        }
    }
}

/// The ordinary read outcome with optional transport and resource observations.
#[derive(Debug)]
pub struct ReadReport {
    pub result: Result<ReadOutcome, RecentSearchError>,
    pub failure: Option<RetryDiagnostics>,
    pub resource_usage: Option<ResourceUsage>,
    /// Optional author metadata learned during a successful memory-backed read.
    pub user_memory: Option<UserMemoryReport>,
}

impl From<Result<ReadOutcome, RecentSearchError>> for ReadReport {
    fn from(result: Result<ReadOutcome, RecentSearchError>) -> Self {
        Self {
            result,
            failure: None,
            resource_usage: None,
            user_memory: None,
        }
    }
}

#[derive(Default)]
pub(super) struct ReadAttempt {
    pub(super) dispatches: u8,
    status: Option<StatusCode>,
    collect_resources: bool,
    resource_usage: Option<ResourceUsage>,
}

impl ReadAttempt {
    pub(super) fn observed() -> Self {
        Self {
            collect_resources: true,
            ..Self::default()
        }
    }

    pub(super) fn received(&mut self, status: StatusCode) {
        self.status = Some(status);
        if self.collect_resources {
            self.resource_usage = Some(ResourceUsage::unclassified(self.status));
        }
    }

    pub(super) fn decoded(&mut self, payload: &Value, clock: &dyn Clock, kind: ResourceKind) {
        if let Some(usage) = &mut self.resource_usage {
            usage.record_decoded(payload, clock, kind);
        }
    }

    pub(super) fn required_step(&self) -> Self {
        Self {
            collect_resources: self.collect_resources,
            ..Self::default()
        }
    }

    pub(super) fn append_required_step(&mut self, step: Self) {
        self.dispatches += step.dispatches;
        self.status = step.status;
        self.append_observations(step);
    }

    pub(super) fn append_observations(&mut self, mut other: Self) {
        if let Some(other) = other.resource_usage() {
            if let Some(usage) = &mut self.resource_usage {
                usage.append(other);
            } else {
                self.resource_usage = Some(other);
            }
        }
    }

    fn resource_usage(&mut self) -> Option<ResourceUsage> {
        self.resource_usage
            .take()
            .or_else(|| (self.dispatches != 0).then(|| ResourceUsage::unclassified(None)))
    }

    pub(super) fn report(mut self, result: Result<ReadOutcome, RecentSearchError>) -> ReadReport {
        let resource_usage = self.resource_usage();
        let retryable = match &result {
            Ok(ReadOutcome::Page(_)) => {
                return ReadReport {
                    result,
                    failure: None,
                    resource_usage,
                    user_memory: None,
                };
            }
            Ok(
                ReadOutcome::ProviderFailure(status)
                | ReadOutcome::ProviderFailureWithProblem(status, _),
            )
            | Err(
                RecentSearchError::ProviderStatus(status)
                | RecentSearchError::ProviderStatusWithProblem(status, _),
            ) => *status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error(),
            Err(
                RecentSearchError::TimedOut
                | RecentSearchError::Transport
                | RecentSearchError::ResponseBody,
            ) => true,
            Err(_) => false,
        };
        let failure = if self.dispatches != 0 {
            RetryDiagnostics {
                request_attempts: self.dispatches,
                retry_attempts: 0,
                backoff_ms: 0,
                stop_reason: if retryable {
                    RetryStopReason::RetryDisabled
                } else {
                    RetryStopReason::NonRetryable
                },
                http_status: self.status,
                retryable,
            }
        } else {
            RetryDiagnostics::not_started()
        };
        ReadReport {
            result,
            failure: Some(failure),
            resource_usage,
            user_memory: None,
        }
    }
}
