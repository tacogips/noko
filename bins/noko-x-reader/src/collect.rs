//! `noko-x-reader collect` reads one bounded JSON config from stdin. The default
//! options collect author windows; `options.mode: "lookup"` selects exact IDs.
//! Both modes preserve the supplied `context` in the CLI JSON envelope.

use std::{
    io::Read,
    path::{Path, PathBuf},
    time::Duration,
};

use noko_clock::SystemClock;
use noko_plugin_x_cli::{Outcome, error};
use noko_plugin_x_core::{env::Secret, error::XErrorCode};
use noko_plugin_x_read::{
    author_cache::{PendingAuthorWrite, execute_cached_read_deferred},
    collect::{AuthorCollection, CollectError, LookupCollection},
    recent_search::execute::{ApiOrigin, ReadExecutor, ReadReport, RecentSearchError},
    sdk_reader::ReadPlan,
    usage_cache::UsageCacheStatus,
};
use serde_json::{Value, json};
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

use crate::{
    not_started_error,
    read_runtime::{CacheOptions, UsageWrite, persist_usage, read_json},
    validated_bearer,
};

const MAX_BYTES: usize = 8_000_000;
const MAX_TIMEOUT: Duration = Duration::from_secs(30);
const CONTEXT_OVERHEAD: usize = 64;
const CONFIG_FIELDS: &[&str] = &[
    "version",
    "options",
    "context",
    "userCache",
    "usageCache",
    "usageScope",
];

enum Collection {
    Lookup(LookupCollection),
    Authors(Box<AuthorCollection>),
}

struct CollectionResult {
    payload: Value,
    accepted_reads: Vec<usize>,
}

impl Collection {
    fn requires_provider(&self) -> bool {
        match self {
            Self::Lookup(lookup) => lookup.requires_provider(),
            Self::Authors(_) => true,
        }
    }

    async fn collect(
        self,
        deadline: Instant,
        cancel: &CancellationToken,
        read: impl AsyncFnMut(ReadPlan) -> ReadReport,
    ) -> Result<CollectionResult, CollectError> {
        match self {
            Self::Lookup(lookup) => {
                let output = lookup
                    .collect_with(&SystemClock, deadline, cancel, read)
                    .await?;
                let accepted_reads = if output.accepts_author_write() {
                    vec![2]
                } else {
                    Vec::new()
                };
                let payload = serde_json::to_value(output).map_err(|_| CollectError::Invalid)?;
                Ok(CollectionResult {
                    payload,
                    accepted_reads,
                })
            }
            Self::Authors(authors) => {
                let output = authors
                    .collect_with(&SystemClock, deadline, cancel, read)
                    .await?;
                Ok(CollectionResult {
                    payload: output.payload,
                    accepted_reads: output.accepted_reads,
                })
            }
        }
    }
}

pub(super) async fn run(
    input: impl Read,
    timeout: Duration,
    credential: impl FnOnce() -> Option<Secret>,
    state_root: impl FnOnce() -> Option<PathBuf>,
) -> Outcome {
    let mut executor = None;
    dispatch(
        input,
        timeout,
        credential,
        state_root,
        async |call| {
            let executor = executor.get_or_insert_with(|| ReadExecutor::new(ApiOrigin::X));
            if let Some(user_dir) = call.user_dir {
                let deferred = execute_cached_read_deferred(
                    user_dir,
                    executor,
                    &call.plan,
                    call.token,
                    call.cancel,
                    &SystemClock,
                )
                .await;
                (deferred.report, deferred.pending_write)
            } else {
                (
                    executor
                        .execute_read_bearer_with_diagnostics(&call.plan, call.token, call.cancel)
                        .await,
                    None,
                )
            }
        },
        persist_usage,
    )
    .await
}

struct ReadCall<'a> {
    plan: ReadPlan,
    token: &'a Secret,
    user_dir: Option<&'a Path>,
    cancel: &'a CancellationToken,
}

async fn dispatch(
    input: impl Read,
    timeout: Duration,
    credential: impl FnOnce() -> Option<Secret>,
    state_root: impl FnOnce() -> Option<PathBuf>,
    mut read: impl for<'a> AsyncFnMut(ReadCall<'a>) -> (ReadReport, Option<PendingAuthorWrite>),
    mut write_usage: impl for<'a> AsyncFnMut(UsageWrite<'a>) -> UsageCacheStatus,
) -> Outcome {
    let deadline = Instant::now() + timeout.min(MAX_TIMEOUT);
    let (collector, context, cache_options) = match read_config(input) {
        Ok(config) => config,
        Err(category) => return not_started_error(category),
    };
    let runtime = if collector.requires_provider() {
        let token = match validated_bearer(credential) {
            Ok(token) => token,
            Err(outcome) => return outcome,
        };
        let caches = match cache_options.authorize(&token, true, state_root) {
            Ok(caches) => caches,
            Err(category) => return not_started_error(category),
        };
        Some((token, caches))
    } else {
        None
    };
    let cancel = CancellationToken::new();
    let mut deferred_usage = Vec::new();
    let mut remaining_usage_bytes = MAX_BYTES;
    let mut pending_authors = Vec::new();
    let mut reads = 0;
    let result = collector
        .collect(deadline, &cancel, async |plan| {
            let Some((token, caches)) = runtime.as_ref() else {
                return Err(RecentSearchError::InvalidRequest).into();
            };
            let user_dir = caches.user_dir(&plan);
            let (report, pending_write) = read(ReadCall {
                plan,
                token,
                user_dir,
                cancel: &cancel,
            })
            .await;
            if let Some((observation, bytes)) = caches.defer_usage(&report, remaining_usage_bytes) {
                remaining_usage_bytes -= bytes;
                deferred_usage.push(observation);
            }
            reads += 1;
            if let Some(pending) = pending_write {
                pending_authors.push((reads, pending));
            }
            report
        })
        .await;
    // A cache write cannot hold up account verification or replace the read's result.
    if let Ok(result) = &result {
        for (ordinal, pending) in pending_authors {
            if Instant::now() >= deadline {
                break;
            }
            if result.accepted_reads.contains(&ordinal) {
                let _ = timeout_at(deadline, pending.finish()).await;
            }
        }
    }
    if let Some((_, caches)) = runtime.as_ref() {
        for observation in deferred_usage {
            caches
                .write_deferred_usage(observation, deadline, &cancel, &mut write_usage)
                .await;
        }
    }
    let result = match result {
        Ok(result) => result,
        Err(failure) => return error(failure.code()),
    };
    let Value::Object(mut payload) = result.payload else {
        return error(XErrorCode::InternalError);
    };
    payload.insert("context".to_owned(), context);
    let payload = Value::Object(payload);
    if !serde_json::to_vec(&payload).is_ok_and(|encoded| encoded.len() <= MAX_BYTES) {
        return error(XErrorCode::ValidationError);
    }
    Outcome {
        code: 0,
        output: json!({"ok": true, "data": payload}),
    }
}

fn read_config(input: impl Read) -> Result<(Collection, Value, CacheOptions), XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    let Value::Object(mut config) = read_json(input, MAX_BYTES)? else {
        return Err(invalid);
    };
    if config
        .keys()
        .any(|key| !CONFIG_FIELDS.contains(&key.as_str()))
        || config.get("version").is_some_and(|version| version != "1")
    {
        return Err(invalid);
    }
    let cache_options = CacheOptions::parse(&config)?;
    let context = config.remove("context").unwrap_or(Value::Null);
    let context_bytes = serde_json::to_vec(&context).map_err(|_| invalid)?.len();
    let budget = MAX_BYTES
        .checked_sub(context_bytes + CONTEXT_OVERHEAD)
        .ok_or(invalid)?;
    let options = config
        .get("options")
        .and_then(Value::as_object)
        .ok_or(invalid)?;
    let collector = match options.get("mode") {
        Some(mode) if mode == "lookup" => Collection::Lookup(
            LookupCollection::parse(&config["options"], budget).map_err(CollectError::code)?,
        ),
        None => Collection::Authors(Box::new(
            AuthorCollection::parse(&config["options"], budget).map_err(CollectError::code)?,
        )),
        Some(_) => return Err(invalid),
    };
    Ok((collector, context, cache_options))
}

#[cfg(test)]
mod tests;
