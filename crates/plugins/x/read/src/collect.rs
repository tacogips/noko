//! Bounded collection through the reader's authenticated transport.

mod author;
pub use author::{AuthorCollection, AuthorCollectionOutput};

use std::collections::HashSet;

use chrono::{DateTime, SecondsFormat};
use http::StatusCode;
use noko_clock::{Clock, InstantUtc};
use noko_plugin_x_core::{env::Secret, error::XErrorCode};
use noko_tool_kit::graphql::{ast::Field, projection::project};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::{
    post_details::{PostFields, valid_id},
    post_lookup::PostLookupRequest,
    recent_search::execute::{ReadExecutor, ReadOutcome, ReadPage, ReadReport, RecentSearchError},
    sdk_reader::{AccountMePlan, PostLookupPlan, ProviderFailure, ReadPlan, WorkflowPolicy},
};

const MAX_OUTPUT_BYTES: usize = 8_000_000;
const MAX_POST_BYTES: usize = 6_000_000;
const MIN_BATCH_BUDGET: usize = 131_072;
const METADATA_RESERVE: usize = 4096;

/// Stable validation and execution failures for collection.
#[derive(Clone, Copy, Debug, Eq, PartialEq, thiserror::Error)]
pub enum CollectError {
    #[error("invalid X collection configuration or output budget")]
    Invalid,
    #[error("X collection authenticated account mismatch")]
    AccountMismatch,
    #[error("X collection cancelled")]
    Cancelled,
    #[error("X collection deadline elapsed")]
    TimedOut,
    #[error("X collection could not verify the authenticated account ({})", .0.as_str())]
    OwnerRead(XErrorCode),
}

impl CollectError {
    /// Existing X error category used by the caller's output envelope.
    pub const fn code(self) -> XErrorCode {
        match self {
            Self::Invalid => XErrorCode::ValidationError,
            Self::AccountMismatch => XErrorCode::PermissionDenied,
            Self::Cancelled | Self::TimedOut => XErrorCode::NetworkFailure,
            Self::OwnerRead(code) => code,
        }
    }
}

/// One admitted exact-ID collection turn.
#[derive(Debug)]
pub struct LookupCollection {
    ids: Vec<String>,
    expected_handle: String,
    account: String,
    maximum: usize,
    start: Option<InstantUtc>,
    end: Option<InstantUtc>,
    links: bool,
    selection: Vec<Field>,
    output_budget: usize,
    body_budget: usize,
}

/// Collected posts and exact pending/deferred bookkeeping.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LookupCollectionOutput {
    pub posts: Vec<Value>,
    pub requested_ids: Vec<String>,
    pub returned_ids: Vec<String>,
    pub deferred_ids: Vec<String>,
    pub pending_ids: Vec<String>,
    pub account_id: String,
    pub complete: bool,
    pub failures: Vec<Value>,
}

impl LookupCollectionOutput {
    /// Optional author deltas are committed only for an admitted lookup batch.
    #[must_use]
    pub fn accepts_author_write(&self) -> bool {
        !self
            .failures
            .iter()
            .any(|failure| failure["code"] == "lookup-unavailable")
    }
}

impl LookupCollection {
    /// Validate all lookup options and reserve enough output space before provider work.
    pub fn parse(config: &Value, output_byte_budget: usize) -> Result<Self, CollectError> {
        const ALLOWED: &[&str] = &[
            "mode",
            "ids",
            "expectedHandle",
            "expectedAccount",
            "maxPosts",
            "start",
            "end",
            "includeStatusLinks",
            "includeCoverageMetadata",
        ];
        let config = config.as_object().ok_or(CollectError::Invalid)?;
        if config.keys().any(|key| !ALLOWED.contains(&key.as_str()))
            || config.get("mode").and_then(Value::as_str) != Some("lookup")
            || !(1..=MAX_OUTPUT_BYTES).contains(&output_byte_budget)
        {
            return Err(CollectError::Invalid);
        }
        let get_text = |key| {
            config
                .get(key)
                .and_then(Value::as_str)
                .ok_or(CollectError::Invalid)
        };
        let account = get_text("expectedAccount")?;
        let expected_handle = get_text("expectedHandle")?;
        if !valid_id(account)
            || !(1..=15).contains(&expected_handle.len())
            || !expected_handle
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
        {
            return Err(CollectError::Invalid);
        }
        let raw_ids = config
            .get("ids")
            .and_then(Value::as_array)
            .filter(|ids| ids.len() <= 5000)
            .ok_or(CollectError::Invalid)?;
        let mut seen = HashSet::new();
        let mut ids = Vec::with_capacity(raw_ids.len());
        for value in raw_ids {
            let id = value
                .as_str()
                .filter(|id| valid_id(id))
                .ok_or(CollectError::Invalid)?;
            if !seen.insert(id) {
                return Err(CollectError::Invalid);
            }
            ids.push(id.to_owned());
        }
        let maximum = match config.get("maxPosts") {
            None => 100,
            Some(value) => value
                .as_u64()
                .filter(|value| (1..=100).contains(value))
                .ok_or(CollectError::Invalid)? as usize,
        };
        let boolean = |key| {
            config
                .get(key)
                .map(|value| value.as_bool().ok_or(CollectError::Invalid))
                .transpose()
                .map(|value| value.unwrap_or(false))
        };
        let bound = |key| {
            config
                .get(key)
                .map(|value| {
                    value
                        .as_str()
                        .and_then(instant)
                        .ok_or(CollectError::Invalid)
                })
                .transpose()
        };
        let start = bound("start")?;
        let end = bound("end")?;
        if matches!((start, end), (Some(start), Some(end)) if start >= end) {
            return Err(CollectError::Invalid);
        }
        let links = boolean("includeStatusLinks")?;
        let coverage = boolean("includeCoverageMetadata")?;
        let mut options = Self {
            ids,
            expected_handle: expected_handle.to_owned(),
            account: account.to_owned(),
            maximum,
            start,
            end,
            links,
            selection: post_fields(0, links, coverage),
            output_budget: output_byte_budget,
            body_budget: 0,
        };
        let metadata = encoded_len(&options.initial_output())?;
        options.body_budget = output_byte_budget
            .checked_sub(metadata + METADATA_RESERVE)
            .ok_or(CollectError::Invalid)?
            .min(MAX_POST_BYTES);
        if options.requires_provider() && options.body_budget < MIN_BATCH_BUDGET {
            return Err(CollectError::Invalid);
        }
        Ok(options)
    }

    /// Empty turns return a complete result without auth, state, or provider access.
    #[must_use]
    pub fn requires_provider(&self) -> bool {
        !self.ids.is_empty()
    }

    /// Execute through the normal reader without optional caller-owned caches.
    pub async fn collect(
        &self,
        executor: &ReadExecutor,
        token: &Secret,
        clock: &dyn Clock,
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<LookupCollectionOutput, CollectError> {
        self.collect_with(clock, deadline, cancel, async |plan| {
            executor
                .execute_read_bearer_with_diagnostics(&plan, token, cancel)
                .await
        })
        .await
    }

    /// Execute the same two typed operations with an injected reader boundary.
    pub async fn collect_with(
        &self,
        clock: &dyn Clock,
        deadline: Instant,
        cancel: &CancellationToken,
        mut read: impl AsyncFnMut(ReadPlan) -> ReadReport,
    ) -> Result<LookupCollectionOutput, CollectError> {
        check_cancel(cancel)?;
        let mut output = self.initial_output();
        if !self.requires_provider() {
            return Ok(output);
        }
        let policy = remaining_policy(deadline)?;
        let owner = call(
            ReadPlan::AccountMe(AccountMePlan { policy }),
            deadline,
            cancel,
            &mut read,
        )
        .await?;
        match &owner.result {
            Ok(ReadOutcome::Page(ReadPage::AccountMe(owner))) => {
                if owner.id != self.account
                    || !owner.username.eq_ignore_ascii_case(&self.expected_handle)
                {
                    return Err(CollectError::AccountMismatch);
                }
            }
            _ => return Err(CollectError::OwnerRead(read_code(&owner))),
        }

        let lookup = self
            .lookup(output.requested_ids.clone(), deadline, cancel, &mut read)
            .await;
        match lookup {
            Err(CollectError::Cancelled) => return Err(CollectError::Cancelled),
            Err(_) => output
                .failures
                .push(unavailable(Some(json!({"code":"NETWORK_FAILURE"})))),
            Ok(report) => {
                if let Ok(ReadOutcome::Page(ReadPage::PostLookup(page))) = report.result {
                    match self.checked_posts(page.posts, &output.requested_ids, clock.now()) {
                        Some(accepted) => {
                            output.posts = accepted.posts;
                            output.returned_ids = output
                                .requested_ids
                                .iter()
                                .filter(|id| accepted.ids.contains(*id))
                                .cloned()
                                .collect();
                            output.pending_ids.retain(|id| !accepted.ids.contains(id));
                            output.complete = output.pending_ids.is_empty();
                            if accepted.skipped > 0 {
                                output.failures.push(json!({
                                    "stage":"lookup", "code":"lookup-body-budget", "count":accepted.skipped
                                }));
                            }
                        }
                        None => output.failures.push(unavailable(None)),
                    }
                } else {
                    output
                        .failures
                        .push(unavailable(Some(diagnostics(&report))));
                }
            }
        }
        check_cancel(cancel)?;
        if encoded_len(&output)? > self.output_budget {
            return Err(CollectError::Invalid);
        }
        Ok(output)
    }

    async fn lookup(
        &self,
        ids: Vec<String>,
        deadline: Instant,
        cancel: &CancellationToken,
        read: &mut impl AsyncFnMut(ReadPlan) -> ReadReport,
    ) -> Result<ReadReport, CollectError> {
        check_cancel(cancel)?;
        let fields = PostFields {
            text: true,
            author: true,
            media: true,
            references: true,
            created_at: true,
            url_entities: self.links,
            ..PostFields::default()
        };
        let policy = remaining_policy(deadline)?;
        let request = PostLookupRequest::for_collection(ids, fields);
        call(
            ReadPlan::PostLookup(PostLookupPlan { request, policy }),
            deadline,
            cancel,
            read,
        )
        .await
    }

    fn checked_posts(
        &self,
        rows: Vec<Value>,
        requested: &[String],
        fetched: InstantUtc,
    ) -> Option<AcceptedPosts> {
        if rows.len() > requested.len() {
            return None;
        }
        let mut seen = HashSet::new();
        let mut accepted = AcceptedPosts::default();
        let fetched = fetched.to_rfc3339_opts(SecondsFormat::Secs, true);
        let mut bytes = 2;
        for row in rows {
            let id = row.get("id")?.as_str()?;
            let timestamp = instant(row.get("createdAt")?.as_str()?)?;
            if !requested.iter().any(|candidate| candidate == id)
                || !seen.insert(id.to_owned())
                || !row.get("text").is_some_and(Value::is_string)
                || self.start.is_some_and(|start| timestamp < start)
                || self.end.is_some_and(|end| timestamp >= end)
            {
                return None;
            }
            let mut selected = project(&row, &self.selection).ok()?;
            selected["_fetched_at"] = json!(fetched);
            selected["_account_id"] = json!(self.account);
            let size = encoded_len(&selected).ok()? + 1;
            if bytes + size > self.body_budget {
                accepted.skipped += 1;
                continue;
            }
            accepted.ids.insert(id.to_owned());
            accepted.posts.push(selected);
            bytes += size;
        }
        Some(accepted)
    }

    fn initial_output(&self) -> LookupCollectionOutput {
        let (requested, deferred) = self.ids.split_at(self.ids.len().min(self.maximum));
        LookupCollectionOutput {
            posts: Vec::new(),
            requested_ids: requested.to_vec(),
            returned_ids: Vec::new(),
            deferred_ids: deferred.to_vec(),
            pending_ids: self.ids.clone(),
            account_id: self.account.clone(),
            complete: self.ids.is_empty(),
            failures: Vec::new(),
        }
    }
}

#[derive(Default)]
struct AcceptedPosts {
    posts: Vec<Value>,
    ids: HashSet<String>,
    skipped: usize,
}

async fn call(
    plan: ReadPlan,
    deadline: Instant,
    cancel: &CancellationToken,
    read: &mut impl AsyncFnMut(ReadPlan) -> ReadReport,
) -> Result<ReadReport, CollectError> {
    check_cancel(cancel)?;
    if Instant::now() >= deadline {
        return Err(CollectError::TimedOut);
    }
    let report = tokio::select! {
        biased;
        () = cancel.cancelled() => return Err(CollectError::Cancelled),
        report = read(plan) => report,
        () = tokio::time::sleep_until(deadline) => return Err(CollectError::TimedOut),
    };
    check_cancel(cancel)?;
    if matches!(report.result, Err(RecentSearchError::Cancelled)) {
        return Err(CollectError::Cancelled);
    }
    Ok(report)
}

fn check_cancel(cancel: &CancellationToken) -> Result<(), CollectError> {
    if cancel.is_cancelled() {
        Err(CollectError::Cancelled)
    } else {
        Ok(())
    }
}

fn remaining_policy(deadline: Instant) -> Result<WorkflowPolicy, CollectError> {
    let timeout = deadline.saturating_duration_since(Instant::now());
    if timeout.is_zero() {
        return Err(CollectError::TimedOut);
    }
    Ok(WorkflowPolicy {
        timeout,
        retries: 0,
        provider_failure: ProviderFailure::Fail,
    })
}

fn instant(raw: &str) -> Option<InstantUtc> {
    (raw.len() <= 64)
        .then_some(raw)
        .and_then(|raw| DateTime::parse_from_rfc3339(raw).ok())
        .map(|date| date.to_utc())
}

fn encoded_len(value: &impl Serialize) -> Result<usize, CollectError> {
    serde_json::to_vec(value)
        .map(|json| json.len())
        .map_err(|_| CollectError::Invalid)
}

fn post_fields(depth: u8, links: bool, coverage: bool) -> Vec<Field> {
    let mut fields = leaves(&["id", "text", "createdAt"]);
    fields.push(field("author", leaves(&["id", "username", "name"])));
    fields.push(field(
        "media",
        leaves(&["kind", "contentType", "sourceUrl", "previewImageUrl"]),
    ));
    if depth < 2 {
        fields.push(field("references", leaves(&["id", "relation"])));
        let nested = post_fields(depth + 1, links, coverage);
        fields.push(field("quote", nested.clone()));
        fields.push(field("repost", nested));
    }
    if links {
        fields.push(field(
            "urlEntities",
            leaves(&["url", "expandedUrl", "displayUrl", "source"]),
        ));
    }
    if coverage {
        fields.extend(leaves(&[
            "mediaCoverageComplete",
            "referenceCoverageComplete",
        ]));
        fields.push(field(
            "mediaAvailability",
            leaves(&["mediaKey", "status", "reason"]),
        ));
        fields.push(field(
            "referenceAvailability",
            leaves(&["postId", "relation", "status", "reason"]),
        ));
    }
    fields
}

fn leaves(names: &[&str]) -> Vec<Field> {
    names.iter().map(|name| field(name, Vec::new())).collect()
}

fn field(name: &str, selection: Vec<Field>) -> Field {
    Field {
        name: name.to_owned(),
        selection,
        arguments: Vec::new(),
        alias: None,
    }
}

fn unavailable(diagnostics: Option<Value>) -> Value {
    let mut failure = json!({"stage":"lookup", "code":"lookup-unavailable"});
    if let Some(diagnostics) = diagnostics {
        failure["diagnostics"] = diagnostics;
    }
    failure
}

fn read_code(report: &ReadReport) -> XErrorCode {
    if let Some((status, _)) = provider_status(report) {
        return match status {
            StatusCode::UNAUTHORIZED => XErrorCode::AuthInvalid,
            StatusCode::FORBIDDEN => XErrorCode::PermissionDenied,
            StatusCode::NOT_FOUND => XErrorCode::ResourceNotFound,
            StatusCode::TOO_MANY_REQUESTS => XErrorCode::RateLimited,
            _ => XErrorCode::UpstreamFailure,
        };
    }
    match &report.result {
        Err(RecentSearchError::InvalidAuthorization) => XErrorCode::AuthInvalid,
        Err(RecentSearchError::InvalidRequest) => XErrorCode::InternalError,
        Err(
            RecentSearchError::TimedOut
            | RecentSearchError::Transport
            | RecentSearchError::Cancelled,
        ) => XErrorCode::NetworkFailure,
        _ => XErrorCode::UpstreamFailure,
    }
}

fn provider_status(report: &ReadReport) -> Option<(StatusCode, Option<&'static str>)> {
    match &report.result {
        Ok(ReadOutcome::ProviderFailure(status))
        | Err(RecentSearchError::ProviderStatus(status)) => Some((*status, None)),
        Ok(ReadOutcome::ProviderFailureWithProblem(status, problem))
        | Err(RecentSearchError::ProviderStatusWithProblem(status, problem)) => {
            Some((*status, Some(problem.as_str())))
        }
        _ => None,
    }
}

fn diagnostics(report: &ReadReport) -> Value {
    let mut safe = json!({"code":read_code(report).as_str()});
    if let Some((status, problem)) = provider_status(report) {
        safe["httpStatus"] = json!(status.as_u16());
        if let Some(problem) = problem {
            safe["providerProblem"] = json!(problem);
        }
    }
    if let Some(failure) = &report.failure {
        if let Some(status) = failure.http_status {
            safe["httpStatus"] = json!(status.as_u16());
        }
        safe["requestAttempts"] = json!(failure.request_attempts);
        safe["retryAttempts"] = json!(failure.retry_attempts);
        safe["backoffMs"] = json!(failure.backoff_ms);
        safe["retryStopReason"] = json!(failure.stop_reason.as_str());
        safe["retryable"] = json!(failure.retryable);
    }
    safe
}
