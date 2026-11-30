//! Shared authenticated transport for bounded X read operations.

use std::{num::NonZeroU64, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{HeaderValue, Method, Request, StatusCode, header};
use noko_clock::{Clock, SystemClock};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, PublicIpGuard, RedirectPolicy};
use noko_plugin_x_core::env::Secret;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::{
    account_me::{self, AccountProfile},
    post_lookup::PostLookupPage,
    sdk_reader::{
        AccountMePlan, PostLookupPlan, ProviderFailure, ReadPlan, RecentSearchPlan, WorkflowPolicy,
    },
};

use super::{RECENT_SEARCH_PATH, RecentSearchPage};

#[path = "author_memory.rs"]
mod author_memory;
#[path = "following_execution.rs"]
mod following_execution;
#[path = "resource_usage.rs"]
mod resource_usage;
#[path = "retry_diagnostics.rs"]
mod retry_diagnostics;
pub use author_memory::UserMemoryReport;
pub use resource_usage::{ObservedResource, ResourceKind, ResourceUsage};
use retry_diagnostics::ReadAttempt;
pub use retry_diagnostics::{ReadReport, RetryDiagnostics, RetryStopReason};

const MAX_RESPONSE_BYTES: u64 = 8 * 1024 * 1024;
const MAX_PROBLEM_BYTES: u64 = 16 * 1024;
const MAX_PROBLEM_TIME: Duration = Duration::from_secs(1);

/// An allowlisted machine diagnostic from an X error response.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderProblem {
    /// The account has reached its monthly spending cap.
    SpendCapReached,
}

impl ProviderProblem {
    /// Stable diagnostic for structured reader output.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::SpendCapReached => "spend-cap-reached",
        }
    }

    fn from_payload(payload: &Value) -> Option<Self> {
        let matches_spend_cap = |entry: &Value| {
            matches!(
                entry.get("type").and_then(Value::as_str),
                Some(
                    "https://api.x.com/2/problems/spend-cap-reached"
                        | "https://api.twitter.com/2/problems/spend-cap-reached"
                )
            )
        };
        (matches_spend_cap(payload)
            || payload
                .get("errors")
                .and_then(Value::as_array)
                .is_some_and(|items| items.iter().take(16).any(matches_spend_cap)))
        .then_some(Self::SpendCapReached)
    }
}

/// Approved HTTPS origins for X API requests.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApiOrigin {
    /// Current X API hostname.
    X,
    /// Legacy Twitter API hostname.
    Twitter,
}

impl ApiOrigin {
    /// Origin without a path or trailing slash.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::X => "https://api.x.com",
            Self::Twitter => "https://api.twitter.com",
        }
    }

    /// Normalized base URI for signing the recent-search request with OAuth 1.
    #[must_use]
    pub fn signature_base_uri(self) -> String {
        format!("{}{RECENT_SEARCH_PATH}", self.as_str())
    }
}

/// Policy-aware result from the provider. Diagnostic text is left out of failures.
#[derive(Debug, PartialEq, Eq)]
pub enum RecentSearchOutcome {
    /// The projected successful response.
    Page(RecentSearchPage),
    /// A non-success HTTP status under a policy that returns provider failures.
    ProviderFailure(StatusCode),
    /// A non-success HTTP status with an allowlisted machine diagnostic.
    ProviderFailureWithProblem(StatusCode, ProviderProblem),
}

/// A successful response from a typed read operation.
#[derive(Debug, PartialEq, Eq)]
pub enum ReadPage {
    /// A recent-search page.
    RecentSearch(RecentSearchPage),
    /// A result for a batch of exact post IDs.
    PostLookup(PostLookupPage),
    /// The authenticated user's account profile.
    AccountMe(AccountProfile),
    /// A bounded page of posts from followed accounts.
    FollowingTimeline(RecentSearchPage),
}

/// Policy-aware result of a read request.
#[derive(Debug, PartialEq, Eq)]
pub enum ReadOutcome {
    /// A successful page.
    Page(ReadPage),
    /// HTTP status when policy returns provider failures as output.
    ProviderFailure(StatusCode),
    /// A non-success HTTP status with an allowlisted machine diagnostic.
    ProviderFailureWithProblem(StatusCode, ProviderProblem),
}

/// A recent-search request failure.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum RecentSearchError {
    #[error("recent search requires a valid OAuth or Bearer authorization header")]
    InvalidAuthorization,
    #[error("recent search request is invalid")]
    InvalidRequest,
    #[error("recent search request was cancelled")]
    Cancelled,
    #[error("recent search deadline elapsed")]
    TimedOut,
    #[error("recent search transport failed")]
    Transport,
    #[error("recent search provider returned HTTP {0}")]
    ProviderStatus(StatusCode),
    #[error("recent search provider returned HTTP {0}")]
    ProviderStatusWithProblem(StatusCode, ProviderProblem),
    #[error("recent search response exceeds {limit} bytes")]
    ResponseTooLarge { limit: u64 },
    #[error("recent search response could not be read")]
    ResponseBody,
    #[error("recent search provider returned invalid JSON")]
    InvalidJson,
    #[error("recent search provider payload is invalid: {0}")]
    InvalidPayload(&'static str),
}

/// Reuse one transport for embedded reads, including across accounts.
///
/// Authorization, cancellation, and deadlines belong to a single execution.
/// The default client refuses redirects and uses ephemeral connections. The
/// executor holds no account cookies, stored credentials, or response cache.
pub struct ReadExecutor {
    client: Arc<dyn HttpDoer>,
    clock: Arc<dyn Clock>,
    origin: ApiOrigin,
    response_limit: u64,
}

/// Compatibility name for callers of the original recent-search executor.
pub type RecentSearchExecutor = ReadExecutor;

impl ReadExecutor {
    /// Construct a retained HTTP client with the provider transport policy.
    #[must_use]
    pub fn new(origin: ApiOrigin) -> Self {
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ip_guard: Some(Arc::new(PublicIpGuard)),
            ..ClientOptions::default()
        });
        Self::with_client(origin, Arc::new(client))
    }

    /// Retain a caller-supplied transport.
    ///
    /// Supply a client that sends the given request without following
    /// redirects, retaining credentials, storing cookies, or caching bodies.
    #[must_use]
    pub fn with_client(origin: ApiOrigin, client: Arc<dyn HttpDoer>) -> Self {
        Self {
            client,
            clock: Arc::new(SystemClock),
            origin,
            response_limit: MAX_RESPONSE_BYTES,
        }
    }

    /// Inject the wall clock used for observed UTC response days.
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.clock = clock;
        self
    }

    /// Set a tighter response limit up to the executor's fixed maximum.
    #[must_use]
    pub fn with_response_limit(mut self, limit: NonZeroU64) -> Self {
        self.response_limit = limit.get().min(MAX_RESPONSE_BYTES);
        self
    }

    /// Base URI to sign with the request's decoded query parameters.
    #[must_use]
    pub fn signature_base_uri(&self) -> String {
        self.origin.signature_base_uri()
    }

    /// Send a planned request with a Bearer token supplied by the caller.
    pub async fn execute_bearer(
        &self,
        plan: &RecentSearchPlan,
        token: &Secret,
        cancel: &CancellationToken,
    ) -> Result<RecentSearchOutcome, RecentSearchError> {
        self.execute(plan, bearer_authorization(token)?, cancel)
            .await
    }

    /// Send one recent-search request under the plan's deadline.
    pub async fn execute(
        &self,
        plan: &RecentSearchPlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
    ) -> Result<RecentSearchOutcome, RecentSearchError> {
        self.execute_recent_search(plan, authorization, cancel, &mut ReadAttempt::default())
            .await
    }

    async fn execute_recent_search(
        &self,
        plan: &RecentSearchPlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
    ) -> Result<RecentSearchOutcome, RecentSearchError> {
        let outcome = self
            .execute_request(
                plan.request.request_target(),
                plan.policy,
                authorization,
                cancel,
                attempt,
                ResourceKind::Post,
            )
            .await?
            .project(|payload| plan.request.project_payload(payload))?;
        Ok(match outcome {
            ProviderResult::Page(page) => RecentSearchOutcome::Page(page),
            ProviderResult::Failure(status, None) => RecentSearchOutcome::ProviderFailure(status),
            ProviderResult::Failure(status, Some(problem)) => {
                RecentSearchOutcome::ProviderFailureWithProblem(status, problem)
            }
        })
    }

    /// Send one exact-ID lookup under the plan's deadline.
    pub async fn execute_lookup(
        &self,
        plan: &PostLookupPlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
    ) -> Result<ReadOutcome, RecentSearchError> {
        self.execute_post_lookup(plan, authorization, cancel, &mut ReadAttempt::default())
            .await
    }

    async fn execute_post_lookup(
        &self,
        plan: &PostLookupPlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
    ) -> Result<ReadOutcome, RecentSearchError> {
        let outcome = self
            .execute_request(
                plan.request.request_target(),
                plan.policy,
                authorization,
                cancel,
                attempt,
                ResourceKind::Post,
            )
            .await?
            .project(|payload| PostLookupPage::from_provider_payload(payload, &plan.request))?;
        Ok(match outcome {
            ProviderResult::Page(page) => ReadOutcome::Page(ReadPage::PostLookup(page)),
            ProviderResult::Failure(status, None) => ReadOutcome::ProviderFailure(status),
            ProviderResult::Failure(status, Some(problem)) => {
                ReadOutcome::ProviderFailureWithProblem(status, problem)
            }
        })
    }

    /// Send any supported typed read operation with the caller's Bearer token.
    pub async fn execute_read_bearer(
        &self,
        plan: &ReadPlan,
        token: &Secret,
        cancel: &CancellationToken,
    ) -> Result<ReadOutcome, RecentSearchError> {
        self.execute_read(plan, token, cancel, &mut ReadAttempt::default())
            .await
    }

    /// Send a typed read with resource observations and diagnostics for failures.
    pub async fn execute_read_bearer_with_diagnostics(
        &self,
        plan: &ReadPlan,
        token: &Secret,
        cancel: &CancellationToken,
    ) -> ReadReport {
        let mut attempt = ReadAttempt::observed();
        let result = self.execute_read(plan, token, cancel, &mut attempt).await;
        attempt.report(result)
    }

    async fn execute_read(
        &self,
        plan: &ReadPlan,
        token: &Secret,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
    ) -> Result<ReadOutcome, RecentSearchError> {
        let authorization = bearer_authorization(token)?;
        match plan {
            ReadPlan::RecentSearch(plan) => {
                let outcome = self
                    .execute_recent_search(plan, authorization, cancel, attempt)
                    .await?;
                Ok(match outcome {
                    RecentSearchOutcome::Page(page) => {
                        ReadOutcome::Page(ReadPage::RecentSearch(page))
                    }
                    RecentSearchOutcome::ProviderFailure(status) => {
                        ReadOutcome::ProviderFailure(status)
                    }
                    RecentSearchOutcome::ProviderFailureWithProblem(status, problem) => {
                        ReadOutcome::ProviderFailureWithProblem(status, problem)
                    }
                })
            }
            ReadPlan::PostLookup(plan) => {
                self.execute_post_lookup(plan, authorization, cancel, attempt)
                    .await
            }
            ReadPlan::AccountMe(plan) => {
                self.execute_account_me(plan, authorization, cancel, attempt)
                    .await
            }
            ReadPlan::FollowingTimeline(plan) => self
                .execute_following_timeline(plan, authorization, cancel, attempt, None)
                .await
                .map(|(outcome, _)| outcome),
        }
    }

    async fn execute_account_me(
        &self,
        plan: &AccountMePlan,
        authorization: HeaderValue,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
    ) -> Result<ReadOutcome, RecentSearchError> {
        let outcome = self
            .execute_request(
                account_me::request_target(),
                plan.policy,
                authorization,
                cancel,
                attempt,
                ResourceKind::User,
            )
            .await?
            .project(AccountProfile::from_provider_payload)?;
        Ok(match outcome {
            ProviderResult::Page(profile) => ReadOutcome::Page(ReadPage::AccountMe(profile)),
            ProviderResult::Failure(status, None) => ReadOutcome::ProviderFailure(status),
            ProviderResult::Failure(status, Some(problem)) => {
                ReadOutcome::ProviderFailureWithProblem(status, problem)
            }
        })
    }

    async fn execute_request(
        &self,
        target: String,
        policy: WorkflowPolicy,
        authorization: HeaderValue,
        cancel: &CancellationToken,
        attempt: &mut ReadAttempt,
        kind: ResourceKind,
    ) -> Result<ProviderResult<Value>, RecentSearchError> {
        if cancel.is_cancelled() {
            return Err(RecentSearchError::Cancelled);
        }
        if policy.timeout.is_zero() {
            return Err(RecentSearchError::TimedOut);
        }
        if policy.retries != 0 {
            return Err(RecentSearchError::InvalidRequest);
        }
        let authorization = protect_authorization(authorization)?;
        let request = Request::builder()
            .method(Method::GET)
            .uri(format!("{}{target}", self.origin.as_str()))
            .header(header::ACCEPT, "application/json")
            .header(header::AUTHORIZATION, authorization)
            .body(Bytes::new())
            .map_err(|_| RecentSearchError::InvalidRequest)?;
        let request_cancel = cancel.child_token();
        let _cancel_on_drop = request_cancel.clone().drop_guard();
        let started = tokio::time::Instant::now();
        let run = async {
            attempt.dispatches = 1;
            let response = self
                .client
                .execute(request, &request_cancel)
                .await
                .map_err(|error| match error {
                    HttpxError::Cancelled => RecentSearchError::Cancelled,
                    _ => RecentSearchError::Transport,
                })?;
            let status = response.status();
            attempt.received(status);
            if !status.is_success() {
                // Give optional diagnostics a separate budget within the
                // request deadline so the known HTTP status remains usable.
                let remaining = policy.timeout.saturating_sub(started.elapsed());
                let problem = match tokio::time::timeout(
                    MAX_PROBLEM_TIME.min(remaining / 2),
                    noko_httpx::read_body(response, self.response_limit.min(MAX_PROBLEM_BYTES)),
                )
                .await
                {
                    Ok(Ok(bytes)) => {
                        serde_json::from_slice::<Value>(&bytes)
                            .ok()
                            .and_then(|payload| {
                                attempt.decoded(&payload, self.clock.as_ref(), kind);
                                ProviderProblem::from_payload(&payload)
                            })
                    }
                    _ => None,
                };
                return match (policy.provider_failure, problem) {
                    (ProviderFailure::Output, problem) => {
                        Ok(ProviderResult::Failure(status, problem))
                    }
                    (ProviderFailure::Fail, None) => Err(RecentSearchError::ProviderStatus(status)),
                    (ProviderFailure::Fail, Some(problem)) => Err(
                        RecentSearchError::ProviderStatusWithProblem(status, problem),
                    ),
                };
            }
            let bytes = noko_httpx::read_body(response, self.response_limit)
                .await
                .map_err(|error| match error {
                    HttpxError::BodyTooLarge { limit } => {
                        RecentSearchError::ResponseTooLarge { limit }
                    }
                    _ => RecentSearchError::ResponseBody,
                })?;
            let payload =
                serde_json::from_slice(&bytes).map_err(|_| RecentSearchError::InvalidJson)?;
            attempt.decoded(&payload, self.clock.as_ref(), kind);
            Ok(ProviderResult::Page(payload))
        };

        tokio::select! {
            biased;
            () = cancel.cancelled() => Err(RecentSearchError::Cancelled),
            result = tokio::time::timeout(policy.timeout, run) => {
                result.map_err(|_| RecentSearchError::TimedOut)?
            }
        }
    }
}

enum ProviderResult<T> {
    Page(T),
    Failure(StatusCode, Option<ProviderProblem>),
}

impl<T> ProviderResult<T> {
    fn project<U>(
        self,
        project: impl FnOnce(T) -> Result<U, &'static str>,
    ) -> Result<ProviderResult<U>, RecentSearchError> {
        match self {
            Self::Page(payload) => project(payload)
                .map(ProviderResult::Page)
                .map_err(RecentSearchError::InvalidPayload),
            Self::Failure(status, problem) => Ok(ProviderResult::Failure(status, problem)),
        }
    }
}

fn bearer_authorization(token: &Secret) -> Result<HeaderValue, RecentSearchError> {
    let token = token.expose();
    if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_graphic()) {
        return Err(RecentSearchError::InvalidAuthorization);
    }
    let value = zeroize::Zeroizing::new(format!("Bearer {token}"));
    HeaderValue::from_str(value.as_str()).map_err(|_| RecentSearchError::InvalidAuthorization)
}

fn protect_authorization(mut value: HeaderValue) -> Result<HeaderValue, RecentSearchError> {
    let accepted = value
        .to_str()
        .ok()
        .and_then(|value| value.split_once(' '))
        .is_some_and(|(scheme, credentials)| {
            (scheme.eq_ignore_ascii_case("OAuth") || scheme.eq_ignore_ascii_case("Bearer"))
                && !credentials.trim().is_empty()
        });
    if !accepted {
        return Err(RecentSearchError::InvalidAuthorization);
    }
    value.set_sensitive(true);
    Ok(value)
}

#[cfg(test)]
#[path = "execute_tests.rs"]
mod tests;
