//! Durable author metadata for a caller with a host-provided plugin state directory.

use std::{
    collections::BTreeMap,
    io,
    path::Path,
    thread,
    time::{Duration, Instant},
};

use noko_clock::{Clock, InstantUtc};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, Identity, OwnerCheck, Root, check_owner_policy, current_euid};
use noko_plugin_x_core::{
    env::Secret,
    memory::{UserMemory, UserMetadata},
};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio_util::sync::CancellationToken;

use crate::{
    recent_search::execute::{
        ReadExecutor, ReadOutcome, ReadReport, RecentSearchError, RetryDiagnostics,
        UserMemoryReport,
    },
    sdk_reader::ReadPlan,
};

const SNAPSHOT: &str = "x-gateway-users-v1.json";
const LOCK: &str = "x-gateway-users-v1.lock";
const MAX_FILE_BYTES: usize = 512 * 1024;
const MAX_DELTA_BYTES: usize = 800_000;
const MAX_ROWS: usize = 10_000;
const TTL_MICROS: i64 = 30 * 86_400 * 1_000_000;
const LOCK_WAIT: Duration = Duration::from_secs(2);
const LOCK_POLL: Duration = Duration::from_millis(5);

const PRIVATE_ROOT: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};

const PRIVATE_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

/// An optional author cache operation failed. Diagnostics omit paths and metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum AuthorCacheError {
    #[error("X author cache is unavailable")]
    Unavailable,
    #[error("X author cache snapshot is invalid")]
    InvalidSnapshot,
    #[error("X author cache delta is invalid or exceeds its bounds")]
    InvalidDelta,
}

/// Status of optional cache maintenance on a successful read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthorCacheStatus {
    /// The snapshot was readable and any additions were saved.
    Ok,
    /// The cache was unavailable for reading or writing.
    WriteUnavailable,
}

impl AuthorCacheStatus {
    /// Stable value for caller-side status reporting.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::WriteUnavailable => "write-unavailable",
        }
    }
}

/// A normal typed read plus optional cache health and unavailable author count.
pub struct CachedAuthorRead {
    /// The read report with its internal author-memory delta removed.
    pub report: ReadReport,
    /// Cache health for successful reads.
    pub cache_status: Option<AuthorCacheStatus>,
    /// Unresolved author count when the executor returned a memory report.
    pub unavailable_count: Option<usize>,
}

/// A read report with its optional author write separated from paid transport.
pub struct DeferredCachedAuthorRead {
    /// The completed typed read, with its internal delta removed.
    pub report: ReadReport,
    /// Optional write that follows the original read deadline and cancellation.
    pub pending_write: Option<PendingAuthorWrite>,
    cache_status: Option<AuthorCacheStatus>,
    unavailable_count: Option<usize>,
}

/// A successful read's author delta may be committed after the page is accepted.
pub struct PendingAuthorWrite {
    cache: AuthorCache,
    delta: Vec<UserMetadata>,
    fetched_at: InstantUtc,
    budget: ReadBudget,
}

impl PendingAuthorWrite {
    /// Attempt one bounded write with the original read deadline.
    pub async fn finish(self) -> AuthorCacheStatus {
        let Self {
            cache,
            delta,
            fetched_at,
            budget,
        } = self;
        if budget
            .cache_task(move |budget| cache.merge_with_budget(&delta, fetched_at, Some(&budget)))
            .await
            .is_some()
        {
            AuthorCacheStatus::Ok
        } else {
            AuthorCacheStatus::WriteUnavailable
        }
    }
}

/// Execute a memory-backed read using host-owned state supplied by the caller.
///
/// Loads the current snapshot before provider I/O and commits only a successful
/// response's validated additions. An unavailable cache is treated as empty.
/// Cache operations run on the blocking pool and hold no lock across provider I/O.
/// The workflow timeout covers preload, provider I/O, and the optional write wait.
/// A completed provider page is kept if the final write wait times out or is
/// cancelled. An atomic filesystem write already entered can finish in the
/// background, since a blocking filesystem call cannot be interrupted here.
pub async fn execute_cached_read(
    state_dir: &Path,
    executor: &ReadExecutor,
    plan: &ReadPlan,
    token: &Secret,
    cancel: &CancellationToken,
    clock: &dyn Clock,
) -> CachedAuthorRead {
    let result =
        execute_cached_read_deferred(state_dir, executor, plan, token, cancel, clock).await;
    let cache_status = match result.pending_write {
        Some(pending) => Some(pending.finish().await),
        None => result.cache_status,
    };
    CachedAuthorRead {
        report: result.report,
        cache_status,
        unavailable_count: result.unavailable_count,
    }
}

/// Return a paid page before attempting its optional durable author write.
pub async fn execute_cached_read_deferred(
    state_dir: &Path,
    executor: &ReadExecutor,
    plan: &ReadPlan,
    token: &Secret,
    cancel: &CancellationToken,
    clock: &dyn Clock,
) -> DeferredCachedAuthorRead {
    let timeout = match plan {
        ReadPlan::RecentSearch(plan) => plan.policy.timeout,
        ReadPlan::PostLookup(plan) => plan.policy.timeout,
        ReadPlan::FollowingTimeline(plan) => plan.policy.timeout,
        ReadPlan::AccountMe(_) => {
            return DeferredCachedAuthorRead {
                report: executor
                    .execute_read_bearer_with_diagnostics(plan, token, cancel)
                    .await,
                cache_status: None,
                unavailable_count: None,
                pending_write: None,
            };
        }
    };
    let budget = ReadBudget {
        started: Instant::now(),
        timeout,
        cancel: cancel.clone(),
    };
    if let Err(error) = budget.remaining() {
        return stopped_read(error);
    }
    let state_dir = state_dir.to_path_buf();
    let now = clock.now();
    let loaded = budget
        .cache_task(move |budget| {
            check_cache_budget(Some(&budget))?;
            let cache = AuthorCache::open(&state_dir)?;
            let memory = cache.load_with_budget(now, Some(&budget))?;
            Ok((cache, memory))
        })
        .await;

    let (cache, memory) = match loaded {
        Some((cache, memory)) => (Some(cache), Ok(memory)),
        None => (None, UserMemory::from_json("[]")),
    };
    let mut plan = plan.clone();
    let remaining = match budget.remaining() {
        Ok(remaining) => remaining,
        Err(error) => return stopped_read(error),
    };
    match &mut plan {
        ReadPlan::RecentSearch(plan) => plan.policy.timeout = remaining,
        ReadPlan::PostLookup(plan) => plan.policy.timeout = remaining,
        ReadPlan::FollowingTimeline(plan) => plan.policy.timeout = remaining,
        ReadPlan::AccountMe(_) => unreachable!("accountMe does not use the author cache"),
    }
    let mut report = match memory {
        Ok(mut memory) => {
            executor
                .execute_read_bearer_with_user_memory(&plan, token, cancel, &mut memory)
                .await
        }
        Err(_) => {
            executor
                .execute_read_bearer_with_diagnostics(&plan, token, cancel)
                .await
        }
    };
    let exchange = report.user_memory.take();
    if !matches!(report.result, Ok(ReadOutcome::Page(_))) {
        return DeferredCachedAuthorRead {
            report,
            cache_status: None,
            unavailable_count: None,
            pending_write: None,
        };
    }

    let UserMemoryReport {
        delta,
        unavailable_count,
    } = exchange.unwrap_or_default();
    let (cache_status, pending_write) = match cache {
        Some(_) if delta.is_empty() => (Some(AuthorCacheStatus::Ok), None),
        Some(cache) => (
            None,
            Some(PendingAuthorWrite {
                cache,
                delta,
                fetched_at: clock.now(),
                budget,
            }),
        ),
        None => (Some(AuthorCacheStatus::WriteUnavailable), None),
    };
    DeferredCachedAuthorRead {
        report,
        cache_status,
        unavailable_count: Some(unavailable_count),
        pending_write,
    }
}

#[derive(Clone)]
struct ReadBudget {
    started: Instant,
    timeout: Duration,
    cancel: CancellationToken,
}

impl ReadBudget {
    fn remaining(&self) -> Result<Duration, RecentSearchError> {
        if self.cancel.is_cancelled() {
            return Err(RecentSearchError::Cancelled);
        }
        let remaining = self.timeout.saturating_sub(self.started.elapsed());
        if remaining.is_zero() {
            return Err(RecentSearchError::TimedOut);
        }
        Ok(remaining)
    }

    async fn cache_task<T: Send + 'static>(
        &self,
        work: impl FnOnce(Self) -> Result<T, AuthorCacheError> + Send + 'static,
    ) -> Option<T> {
        let timeout = tokio::time::sleep(self.remaining().ok()?);
        let budget = Self {
            cancel: self.cancel.child_token(),
            ..self.clone()
        };
        let _stop_work = budget.cancel.clone().drop_guard();
        let mut task = tokio::task::spawn_blocking(move || work(budget));
        let value = tokio::select! {
            biased;
            () = self.cancel.cancelled() => None,
            () = timeout => None,
            result = &mut task => result.ok().and_then(Result::ok),
        };
        if value.is_none() {
            task.abort();
        }
        self.remaining().ok()?;
        value
    }
}

fn stopped_read(error: RecentSearchError) -> DeferredCachedAuthorRead {
    let mut report = ReadReport::from(Err(error));
    report.failure = Some(RetryDiagnostics::not_started());
    DeferredCachedAuthorRead {
        report,
        cache_status: None,
        unavailable_count: None,
        pending_write: None,
    }
}

fn check_cache_budget(budget: Option<&ReadBudget>) -> Result<(), AuthorCacheError> {
    if let Some(budget) = budget {
        budget
            .remaining()
            .map_err(|_| AuthorCacheError::Unavailable)?;
    }
    Ok(())
}

/// Cross-invocation author metadata rooted at the host's `NOKO_PLUGIN_STATE_DIR`.
///
/// The caller supplies the already-authorized root and owns workflow configuration,
/// envelope handling, and cache status. Each local operation opens the current
/// snapshot under the lock. The lock is never held across a provider request.
pub struct AuthorCache {
    root: Root,
}

impl AuthorCache {
    /// Pin an existing absolute, owner-only state directory without following links.
    pub fn open(state_dir: &Path) -> Result<Self, AuthorCacheError> {
        if !state_dir.is_absolute() {
            return Err(AuthorCacheError::Unavailable);
        }
        let root = Root::open(state_dir, true, None).map_err(unavailable)?;
        let info = root.stat_at("").map_err(unavailable)?.info;
        check_owner_policy(&info, &PRIVATE_ROOT, current_euid()).map_err(unavailable)?;
        Ok(Self { root })
    }

    /// Load a fresh, validated snapshot of entries whose 30-day TTL remains live.
    pub fn load(&self, now: InstantUtc) -> Result<UserMemory, AuthorCacheError> {
        self.load_with_budget(now, None)
    }

    fn load_with_budget(
        &self,
        now: InstantUtc,
        budget: Option<&ReadBudget>,
    ) -> Result<UserMemory, AuthorCacheError> {
        let (_lock, _) = self.lock(LockMode::Shared, budget)?;
        let entries = self.read()?;
        let cutoff = now.timestamp_micros() - TTL_MICROS;
        let live: Vec<_> = entries
            .values()
            .filter(|record| record.fetched_at_micros > cutoff)
            .map(|record| &record.user)
            .collect();
        let json = serde_json::to_string(&live).map_err(|_| AuthorCacheError::InvalidSnapshot)?;
        UserMemory::from_json(&json).map_err(|_| AuthorCacheError::InvalidSnapshot)
    }

    /// Merge a bounded JSON delta consumed from a successful SDK result.
    ///
    /// A malformed delta is rejected without opening or modifying the snapshot.
    pub fn merge_json(&self, delta: &str, fetched_at: InstantUtc) -> Result<(), AuthorCacheError> {
        let users = UserMemory::from_json(delta).map_err(|_| AuthorCacheError::InvalidDelta)?;
        let users: Vec<_> = users.entries().cloned().collect();
        self.merge(&users, fetched_at)
    }

    /// Merge validated newly acquired users, preserving a newer concurrent value.
    ///
    /// The caller passes the original fetch time, even if the merge is delayed.
    /// Capacity is recovered first by removing expired entries and then by
    /// evicting the oldest fetched entries. Reads do not renew the TTL.
    pub fn merge(
        &self,
        delta: &[UserMetadata],
        fetched_at: InstantUtc,
    ) -> Result<(), AuthorCacheError> {
        self.merge_with_budget(delta, fetched_at, None)
    }

    fn merge_with_budget(
        &self,
        delta: &[UserMetadata],
        fetched_at: InstantUtc,
        budget: Option<&ReadBudget>,
    ) -> Result<(), AuthorCacheError> {
        check_cache_budget(budget)?;
        validate_delta(delta)?;
        if delta.is_empty() {
            return Ok(());
        }

        let (_lock, identity) = self.lock(LockMode::Exclusive, budget)?;
        let mut entries = self.read()?;
        let fetched_at_micros = fetched_at.timestamp_micros();
        let cutoff = fetched_at_micros - TTL_MICROS;
        entries.retain(|_, record| record.fetched_at_micros > cutoff);
        for user in delta {
            if entries
                .get(user.id())
                .is_some_and(|record| record.fetched_at_micros > fetched_at_micros)
            {
                continue;
            }
            entries.insert(
                user.id().to_owned(),
                StoredUser {
                    fetched_at_micros,
                    user: user.clone(),
                },
            );
        }

        let snapshot = bounded_snapshot(&mut entries)?;
        self.check_lock(identity)?;
        check_cache_budget(budget)?;
        self.root
            .write_atomic(SNAPSHOT, &snapshot, 0o600)
            .map_err(unavailable)
    }

    fn lock(
        &self,
        mode: LockMode,
        budget: Option<&ReadBudget>,
    ) -> Result<(LockFile, Identity), AuthorCacheError> {
        let started = Instant::now();
        let (file, info) = loop {
            check_cache_budget(budget)?;
            match self.root.open_lock_file(LOCK, 0o600) {
                Ok(opened) => break opened,
                // A concurrent first creation can make openat transiently report
                // ENOENT on macOS. The parent is already held by descriptor.
                Err(FsafeError::Io { source, .. })
                    if source.kind() == io::ErrorKind::NotFound
                        && started.elapsed() < LOCK_WAIT =>
                {
                    thread::sleep(LOCK_POLL);
                }
                Err(error) => return Err(unavailable(error)),
            }
        };
        check_owner_policy(&info, &PRIVATE_FILE, current_euid()).map_err(unavailable)?;
        let lock = LockFile::from_file(file);
        loop {
            check_cache_budget(budget)?;
            if lock
                .try_lock(mode)
                .map_err(|_| AuthorCacheError::Unavailable)?
            {
                break;
            }
            if started.elapsed() >= LOCK_WAIT {
                return Err(AuthorCacheError::Unavailable);
            }
            thread::sleep(LOCK_POLL);
        }
        self.check_lock(info.identity)?;
        check_cache_budget(budget)?;
        Ok((lock, info.identity))
    }

    fn check_lock(&self, identity: Identity) -> Result<(), AuthorCacheError> {
        let info = self.root.stat_at(LOCK).map_err(unavailable)?.info;
        check_owner_policy(&info, &PRIVATE_FILE, current_euid()).map_err(unavailable)?;
        if info.identity != identity {
            return Err(AuthorCacheError::Unavailable);
        }
        Ok(())
    }

    fn read(&self) -> Result<BTreeMap<String, StoredUser>, AuthorCacheError> {
        let bytes =
            match self
                .root
                .read_file_checked(SNAPSHOT, MAX_FILE_BYTES as u64, &PRIVATE_FILE)
            {
                Ok(bytes) => bytes,
                Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
                    return Ok(BTreeMap::new());
                }
                Err(FsafeError::TooLarge) => return Err(AuthorCacheError::InvalidSnapshot),
                Err(_) => return Err(AuthorCacheError::Unavailable),
            };
        let rows: Vec<&RawValue> =
            serde_json::from_slice(&bytes).map_err(|_| AuthorCacheError::InvalidSnapshot)?;
        if rows.len() > MAX_ROWS {
            return Err(AuthorCacheError::InvalidSnapshot);
        }
        let mut entries = BTreeMap::new();
        for row in rows {
            if !row.get().starts_with('{') {
                return Err(AuthorCacheError::InvalidSnapshot);
            }
            let entry: WireStoredUser<'_> =
                serde_json::from_str(row.get()).map_err(|_| AuthorCacheError::InvalidSnapshot)?;
            if InstantUtc::from_timestamp_micros(entry.fetched_at_micros).is_none() {
                return Err(AuthorCacheError::InvalidSnapshot);
            }
            let user = UserMemory::from_json(&format!("[{}]", entry.user.get()))
                .map_err(|_| AuthorCacheError::InvalidSnapshot)?;
            let user = user
                .entries()
                .next()
                .ok_or(AuthorCacheError::InvalidSnapshot)?
                .clone();
            let stored = StoredUser {
                fetched_at_micros: entry.fetched_at_micros,
                user,
            };
            if entries
                .insert(stored.user.id().to_owned(), stored)
                .is_some()
            {
                return Err(AuthorCacheError::InvalidSnapshot);
            }
        }
        Ok(entries)
    }
}

#[derive(Serialize)]
struct StoredUser {
    fetched_at_micros: i64,
    user: UserMetadata,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WireStoredUser<'a> {
    fetched_at_micros: i64,
    #[serde(borrow)]
    user: &'a RawValue,
}

fn validate_delta(delta: &[UserMetadata]) -> Result<(), AuthorCacheError> {
    if delta.len() > MAX_ROWS {
        return Err(AuthorCacheError::InvalidDelta);
    }
    let mut bytes = 2 + delta.len().saturating_sub(1);
    for user in delta {
        bytes += serde_json::to_vec(user)
            .map_err(|_| AuthorCacheError::InvalidDelta)?
            .len();
        if bytes > MAX_DELTA_BYTES {
            return Err(AuthorCacheError::InvalidDelta);
        }
    }
    Ok(())
}

fn bounded_snapshot(
    entries: &mut BTreeMap<String, StoredUser>,
) -> Result<Vec<u8>, AuthorCacheError> {
    let mut candidates = Vec::new();
    // A nonempty JSON array costs one byte plus each row and a separator.
    let mut bytes = 1;
    for (id, record) in entries.iter() {
        let row_bytes = serde_json::to_vec(record)
            .map_err(|_| AuthorCacheError::InvalidSnapshot)?
            .len()
            + 1;
        bytes += row_bytes;
        candidates.push((record.fetched_at_micros, id.clone(), row_bytes));
    }
    candidates.sort_unstable();
    for (_, id, row_bytes) in candidates {
        if bytes <= MAX_FILE_BYTES && entries.len() <= MAX_ROWS {
            break;
        }
        entries.remove(&id);
        bytes -= row_bytes;
    }
    serde_json::to_vec(&entries.values().collect::<Vec<_>>())
        .map_err(|_| AuthorCacheError::InvalidSnapshot)
}

fn unavailable(_: FsafeError) -> AuthorCacheError {
    AuthorCacheError::Unavailable
}
