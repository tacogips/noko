use std::{
    ffi::OsStr,
    io::Read,
    path::{Path, PathBuf},
};

use noko_clock::{Clock, InstantUtc, SystemClock};
use noko_plugin_x_core::{env::Secret, error::XErrorCode};
use noko_plugin_x_read::{
    author_cache::{CachedAuthorRead, execute_cached_read},
    recent_search::execute::{ReadExecutor, ReadOutcome, ReadReport, ResourceUsage},
    sdk_reader::ReadPlan,
    usage_cache::{UsageCacheStatus, UsageScope, record_usage},
};
use serde_json::{Map, Value};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

pub(super) fn read_json(input: impl Read, input_bound: usize) -> Result<Value, XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    let mut bytes = Vec::new();
    input
        .take((input_bound + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid)?;
    if bytes.len() > input_bound {
        return Err(invalid);
    }
    serde_json::from_slice(&bytes).map_err(|_| invalid)
}

pub(super) fn supports_user_cache(plan: &ReadPlan) -> bool {
    matches!(
        plan,
        ReadPlan::RecentSearch(_) | ReadPlan::PostLookup(_) | ReadPlan::FollowingTimeline(_)
    )
}

pub(super) struct CacheOptions {
    user: bool,
    usage: bool,
    explicit_scope: Option<UsageScope>,
}

impl CacheOptions {
    pub(super) fn parse(config: &Map<String, Value>) -> Result<Self, XErrorCode> {
        let invalid = XErrorCode::ValidationError;
        let flag = |name| {
            config
                .get(name)
                .map_or(Ok(false), |value| value.as_bool().ok_or(invalid))
        };
        let explicit_scope = config
            .get("usageScope")
            .map(|value| {
                let scope = value.as_str().ok_or(invalid)?;
                UsageScope::new(Some(scope), None).map_err(|_| invalid)
            })
            .transpose()?;
        Ok(Self {
            user: flag("userCache")?,
            usage: flag("usageCache")?,
            explicit_scope,
        })
    }

    pub(super) fn authorize(
        self,
        token: &Secret,
        author_relevant: bool,
        state_root: impl FnOnce() -> Option<PathBuf>,
    ) -> Result<ReadCaches, XErrorCode> {
        let invalid = XErrorCode::ValidationError;
        let scope = if self.usage {
            Some(
                self.explicit_scope
                    .map_or_else(|| UsageScope::new(None, Some(token)), Ok)
                    .map_err(|_| invalid)?,
            )
        } else {
            None
        };
        let user = self.user && author_relevant;
        let state_dir = if user || scope.is_some() {
            Some(
                state_root()
                    .filter(|path| path.is_absolute())
                    .ok_or(invalid)?,
            )
        } else {
            None
        };
        Ok(ReadCaches {
            user,
            scope,
            state_dir,
        })
    }
}

pub(super) struct ReadCaches {
    user: bool,
    scope: Option<UsageScope>,
    state_dir: Option<PathBuf>,
}

impl ReadCaches {
    pub(super) fn user_dir(&self, plan: &ReadPlan) -> Option<&Path> {
        if self.user && supports_user_cache(plan) {
            self.state_dir.as_deref()
        } else {
            None
        }
    }

    pub(super) async fn record(
        &self,
        report: &ReadReport,
        deadline: Instant,
        cancel: &CancellationToken,
        write_usage: impl for<'a> AsyncFnOnce(UsageWrite<'a>) -> UsageCacheStatus,
    ) -> Option<UsageCacheStatus> {
        let write = self.usage_write(
            report.resource_usage.as_ref(),
            SystemClock.now(),
            deadline,
            cancel,
        )?;
        if !provider_evidence(report) {
            return Some(UsageCacheStatus::Unsupported);
        }
        Some(write_usage(write).await)
    }

    pub(super) fn defer_usage(
        &self,
        report: &ReadReport,
        remaining_bytes: usize,
    ) -> Option<(DeferredUsage, usize)> {
        if self.scope.is_none() || !provider_evidence(report) {
            return None;
        }
        // Keep the collector's deferred queue within its output ceiling.
        // Fixed overhead also bounds the number of empty observations retained.
        let bytes = report.resource_usage.as_ref().map_or(256, |usage| {
            usage.resources.iter().fold(256_usize, |size, row| {
                size.saturating_add(192 + row.id_hash.len() + row.utc_day.len())
            })
        });
        if bytes > remaining_bytes {
            return None;
        }
        Some((
            DeferredUsage {
                observation: report.resource_usage.clone(),
                recorded_at: SystemClock.now(),
            },
            bytes,
        ))
    }

    pub(super) async fn write_deferred_usage(
        &self,
        deferred: DeferredUsage,
        deadline: Instant,
        cancel: &CancellationToken,
        write_usage: impl for<'a> AsyncFnOnce(UsageWrite<'a>) -> UsageCacheStatus,
    ) {
        if let Some(write) = self.usage_write(
            deferred.observation.as_ref(),
            deferred.recorded_at,
            deadline,
            cancel,
        ) {
            let _ = write_usage(write).await;
        }
    }

    fn usage_write<'a>(
        &'a self,
        observation: Option<&'a ResourceUsage>,
        recorded_at: InstantUtc,
        deadline: Instant,
        cancel: &'a CancellationToken,
    ) -> Option<UsageWrite<'a>> {
        Some(UsageWrite {
            state_dir: self.state_dir.as_deref()?,
            scope: self.scope.as_ref()?,
            observation,
            recorded_at,
            deadline,
            cancel,
        })
    }
}

fn provider_evidence(report: &ReadReport) -> bool {
    matches!(&report.result, Ok(ReadOutcome::Page(_)))
        || report
            .failure
            .is_some_and(|diagnostics| diagnostics.request_attempts > 0)
}

pub(super) struct DeferredUsage {
    observation: Option<ResourceUsage>,
    recorded_at: InstantUtc,
}

pub(super) fn host_state_dir() -> Option<PathBuf> {
    if std::env::var_os("NOKO_PLUGIN_ID").as_deref() != Some(OsStr::new("x")) {
        return None;
    }
    std::env::var_os("NOKO_PLUGIN_STATE_DIR").map(PathBuf::from)
}

pub(super) async fn execute_read(
    executor: &ReadExecutor,
    plan: &ReadPlan,
    token: &Secret,
    user_dir: Option<&Path>,
    cancel: &CancellationToken,
) -> CachedAuthorRead {
    if let Some(path) = user_dir {
        return execute_cached_read(path, executor, plan, token, cancel, &SystemClock).await;
    }
    CachedAuthorRead {
        report: executor
            .execute_read_bearer_with_diagnostics(plan, token, cancel)
            .await,
        cache_status: None,
        unavailable_count: None,
    }
}

pub(super) struct UsageWrite<'a> {
    state_dir: &'a Path,
    scope: &'a UsageScope,
    pub(super) observation: Option<&'a ResourceUsage>,
    recorded_at: InstantUtc,
    pub(super) deadline: Instant,
    pub(super) cancel: &'a CancellationToken,
}

pub(super) async fn persist_usage(write: UsageWrite<'_>) -> UsageCacheStatus {
    record_usage(
        write.state_dir,
        write.scope,
        write.observation,
        write.recorded_at,
        write.deadline,
        write.cancel,
    )
    .await
}
