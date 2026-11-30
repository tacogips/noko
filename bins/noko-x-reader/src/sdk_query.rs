//! Standalone SDK reader binding. `noko-x-reader sdk-query [--json] [--pretty]
//! [--timeout-ms N] [--retry 0]` reads one bare JSON config from stdin (up to
//! 8 MiB). Success uses the CLI JSON envelope around a GraphQL result.
//! The 30-second ceiling applies to the read and any opted-in cache work.
//! `usageCache: true` requires the host's private plugin state directory.
//! An optional `usageScope` is a stable application identifier; otherwise the
//! cache derives the scope from the credential used for the request.
//! Following timeline reuses local author metadata and learns from returned
//! expansions without starting extra provider requests.

use std::{
    future::Future,
    io::Read,
    path::{Path, PathBuf},
    time::Duration,
};

use noko_plugin_x_cli::Outcome;
use noko_plugin_x_core::{env::Secret, error::XErrorCode};
use noko_plugin_x_read::{
    author_cache::CachedAuthorRead,
    recent_search::execute::{
        ApiOrigin, ReadExecutor, ReadPage, ReadReport, RecentSearchError, ResourceUsage,
    },
    sdk_reader::{PlannedRead, ProviderFailure, ReadPlan, plan_read},
    usage_cache::UsageCacheStatus,
};
use serde_json::{Value, json};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use crate::{
    not_started_error, read_page,
    read_runtime::{CacheOptions, UsageWrite, execute_read, read_json, supports_user_cache},
    request_error, validated_bearer,
};

const MAX_INPUT_BYTES: usize = 8 * 1024 * 1024;
const MAX_TIMEOUT: Duration = Duration::from_secs(30);
const CONFIG_FIELDS: &[&str] = &[
    "version",
    "operation",
    "queryTemplate",
    "arguments",
    "select",
    "selection",
    "providerFailure",
    "userCache",
    "usageCache",
    "usageScope",
];

pub(super) async fn dispatch<F>(
    input: impl Read,
    timeout: Duration,
    credential: impl FnOnce() -> Option<Secret>,
    state_root: impl FnOnce() -> Option<PathBuf>,
    execute: impl FnOnce(ReadPlan, Secret, Option<PathBuf>, CancellationToken) -> F,
    write_usage: impl for<'a> AsyncFnOnce(UsageWrite<'a>) -> UsageCacheStatus,
) -> Outcome
where
    F: Future<Output = CachedAuthorRead>,
{
    let invalid = XErrorCode::ValidationError;
    let (config, cache_options) = match read_config(input) {
        Ok(config) => config,
        Err(category) => return not_started_error(category),
    };
    let timeout = timeout.min(MAX_TIMEOUT);
    let deadline = Instant::now() + timeout;
    let PlannedRead {
        mut plan,
        projection,
    } = match plan_read(&config, timeout, timeout) {
        Ok(Some(plan)) => plan,
        Ok(None) => return not_started_error(XErrorCode::Unsupported),
        Err(_) => return not_started_error(invalid),
    };
    let token = match validated_bearer(credential) {
        Ok(token) => token,
        Err(outcome) => return outcome,
    };
    let caches = match cache_options.authorize(&token, supports_user_cache(&plan), state_root) {
        Ok(caches) => caches,
        Err(category) => return not_started_error(category),
    };
    let policy = match &mut plan {
        ReadPlan::RecentSearch(plan) => &mut plan.policy,
        ReadPlan::PostLookup(plan) => &mut plan.policy,
        ReadPlan::AccountMe(plan) => &mut plan.policy,
        ReadPlan::FollowingTimeline(plan) => &mut plan.policy,
    };
    let provider_failure = policy.provider_failure;
    policy.timeout = deadline.saturating_duration_since(Instant::now());
    if policy.timeout.is_zero() {
        return not_started_error(XErrorCode::NetworkFailure);
    }
    let user_cache_dir = caches.user_dir(&plan).map(Path::to_path_buf);
    let cancel = CancellationToken::new();
    let CachedAuthorRead {
        report,
        cache_status,
        unavailable_count,
    } = execute(plan, token, user_cache_dir, cancel.clone()).await;
    let usage_cache_status = caches.record(&report, deadline, &cancel, write_usage).await;
    let ReadReport {
        result,
        failure,
        resource_usage,
        ..
    } = report;
    let usage = resource_usage.as_ref();
    let attempted = failure.is_some_and(|diagnostics| diagnostics.request_attempts > 0);
    let can_output_failure = provider_failure == ProviderFailure::Output
        && attempted
        && !matches!(
            &result,
            Err(RecentSearchError::Cancelled
                | RecentSearchError::InvalidRequest
                | RecentSearchError::InvalidAuthorization)
        );
    let error_usage = if can_output_failure { None } else { usage };
    let page = match read_page(result, failure, error_usage) {
        Ok(page) => page,
        Err(outcome) if can_output_failure => {
            let mut output = json!({
                "data": null,
                "errors": [{
                    "message": "X provider request failed",
                    "extensions": outcome.output["error"],
                }],
            });
            add_usage_extensions(&mut output, usage, usage_cache_status);
            return success(output);
        }
        Err(outcome) => {
            return with_usage_cache_status(outcome, usage_cache_status);
        }
    };
    let mut output = if let Some(projection) = projection {
        match projection.project(page) {
            Ok(output) => output,
            Err(category) => {
                return with_usage_cache_status(
                    request_error(category, None, None, usage),
                    usage_cache_status,
                );
            }
        }
    } else {
        default_output(page)
    };
    add_usage_extensions(&mut output, usage, usage_cache_status);
    if let Some(status) = cache_status {
        output["extensions"]["userCacheStatus"] = json!(status.as_str());
    }
    if let Some(count) = unavailable_count {
        output["extensions"]["userMemoryUnavailableCount"] = json!(count);
    }
    success(output)
}

fn read_config(input: impl Read) -> Result<(Value, CacheOptions), XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    let config = read_json(input, MAX_INPUT_BYTES)?;
    let object = config.as_object().ok_or(invalid)?;
    if object
        .keys()
        .any(|key| !CONFIG_FIELDS.contains(&key.as_str()))
    {
        return Err(XErrorCode::Unsupported);
    }
    if object.get("version").is_some_and(|version| version != "1") {
        return Err(invalid);
    }
    let options = CacheOptions::parse(object)?;
    Ok((config, options))
}

pub(super) async fn execute(
    plan: ReadPlan,
    token: Secret,
    state_dir: Option<PathBuf>,
    cancel: CancellationToken,
) -> CachedAuthorRead {
    let executor = ReadExecutor::new(ApiOrigin::X);
    execute_read(&executor, &plan, &token, state_dir.as_deref(), &cancel).await
}

fn add_usage_extensions(
    output: &mut Value,
    usage: Option<&ResourceUsage>,
    status: Option<UsageCacheStatus>,
) {
    if let Some(usage) = usage {
        output["extensions"]["resourceUsage"] = json!(usage);
    }
    if let Some(status) = status {
        output["extensions"]["usageCacheStatus"] = json!(status.as_str());
    }
}

fn with_usage_cache_status(mut outcome: Outcome, status: Option<UsageCacheStatus>) -> Outcome {
    if let Some(status) = status {
        outcome.output["error"]["usageCacheStatus"] = json!(status.as_str());
    }
    outcome
}

fn default_output(page: ReadPage) -> Value {
    match page {
        ReadPage::RecentSearch(mut page) => {
            for post in &mut page.posts {
                if let Some(object) = post.as_object_mut() {
                    object.retain(|field, value| {
                        matches!(field.as_str(), "id" | "text") && value.is_string()
                    });
                }
            }
            json!({"data": {"searchPosts": page}})
        }
        ReadPage::FollowingTimeline(page) => json!({"data": {"followingTimeline": page}}),
        ReadPage::PostLookup(page) => json!({"data": {"posts": page}}),
        ReadPage::AccountMe(profile) => json!({"data": {"accountMe": profile}}),
    }
}

fn success(output: Value) -> Outcome {
    Outcome {
        code: 0,
        output: json!({"ok": true, "data": output}),
    }
}

#[cfg(test)]
mod tests;
