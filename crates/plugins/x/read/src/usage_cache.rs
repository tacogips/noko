//! Private, bounded storage for observations from real X transport attempts.

use std::{fmt, fmt::Write as _, io, path::Path, thread, time::Duration};

use noko_clock::InstantUtc;
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, OwnerCheck, Root, StatInfo, check_owner_policy, current_euid};
use noko_plugin_x_core::env::Secret;
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use tokio::{task, time::Instant};
use tokio_util::sync::CancellationToken;

use crate::recent_search::execute::ResourceUsage;

const SNAPSHOT: &str = "x-gateway-usage-v1.jsonl";
const LOCK: &str = "x-gateway-usage-v1.lock";
const MAX_BYTES: usize = 10 * 1024 * 1024;
const TTL_MICROS: i64 = 35 * 86_400 * 1_000_000;
const FUTURE_SKEW_MICROS: i64 = 5 * 60 * 1_000_000;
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

/// Outcome of the optional usage observation write.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UsageCacheStatus {
    /// An observed transport result was stored.
    Stored,
    /// No private store or scope was available for the write.
    Unavailable,
    /// The result contained no transport observation.
    Unsupported,
    /// The observation or configured scope failed validation.
    Invalid,
}

impl UsageCacheStatus {
    /// Stable value for caller-side status reporting.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Stored => "stored",
            Self::Unavailable => "unavailable",
            Self::Unsupported => "unsupported",
            Self::Invalid => "invalid",
        }
    }
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum ScopeKind {
    ConfiguredApplication,
    Credential,
}

/// An application partition represented only by its SHA-256 fingerprint.
#[derive(Clone)]
pub struct UsageScope {
    hash: String,
    kind: ScopeKind,
}

impl fmt::Debug for UsageScope {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("UsageScope").finish_non_exhaustive()
    }
}

impl UsageScope {
    /// Validate an explicit application identifier or fingerprint the supplied credential.
    pub fn new(
        explicit: Option<&str>,
        credential: Option<&Secret>,
    ) -> Result<Self, UsageCacheStatus> {
        let (value, kind) = if let Some(explicit) = explicit {
            if !(1..=128).contains(&explicit.len())
                || !explicit
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
            {
                return Err(UsageCacheStatus::Invalid);
            }
            (explicit, ScopeKind::ConfiguredApplication)
        } else {
            let credential = credential
                .map(Secret::expose)
                .filter(|value| {
                    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_graphic())
                })
                .ok_or(UsageCacheStatus::Unavailable)?;
            (credential, ScopeKind::Credential)
        };
        let mut hash = String::with_capacity(64);
        for byte in digest(&SHA256, value.as_bytes()).as_ref() {
            let _ = write!(hash, "{byte:02x}");
        }
        Ok(Self { hash, kind })
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Entry {
    recorded_at_micros: i64,
    application_scope: String,
    scope_kind: ScopeKind,
    observation: Option<ResourceUsage>,
    telemetry_status: UsageCacheStatus,
}

impl Entry {
    fn valid(&self) -> bool {
        InstantUtc::from_timestamp_micros(self.recorded_at_micros).is_some()
            && ResourceUsage::valid_hash(&self.application_scope)
            && match (&self.observation, self.telemetry_status) {
                (Some(observation), UsageCacheStatus::Stored) => observation.valid_for_storage(),
                (None, UsageCacheStatus::Unsupported | UsageCacheStatus::Invalid) => true,
                _ => false,
            }
    }
}

/// Record typed observations from a successful or failed read without starting provider work.
///
/// The caller supplies a private absolute state directory, recorded time, and
/// its existing monotonic deadline. Timeout or cancellation stops waiting for
/// the store. A filesystem write already in progress may finish atomically.
pub async fn record_usage(
    state_dir: &Path,
    scope: &UsageScope,
    observation: Option<&ResourceUsage>,
    recorded_at: InstantUtc,
    deadline: Instant,
    cancel: &CancellationToken,
) -> UsageCacheStatus {
    let worker_cancel = cancel.child_token();
    let _cancel_on_drop = worker_cancel.clone().drop_guard();
    let budget = WriteBudget {
        deadline,
        cancel: worker_cancel,
    };
    if budget.check().is_none() {
        return UsageCacheStatus::Unavailable;
    }
    let (observation, telemetry_status) = match observation {
        Some(value) if value.valid_for_storage() => (Some(value.clone()), UsageCacheStatus::Stored),
        Some(_) => (None, UsageCacheStatus::Invalid),
        None => (None, UsageCacheStatus::Unsupported),
    };
    let entry = Entry {
        recorded_at_micros: recorded_at.timestamp_micros(),
        application_scope: scope.hash.clone(),
        scope_kind: scope.kind,
        observation,
        telemetry_status,
    };
    let state_dir = state_dir.to_path_buf();
    let mut worker = task::spawn_blocking(move || persist(&state_dir, &entry, &budget));
    let result = tokio::select! {
        biased;
        () = cancel.cancelled() => None,
        () = tokio::time::sleep_until(deadline) => None,
        result = &mut worker => result.ok().flatten(),
    };
    if result.is_none() {
        worker.abort();
    }
    result.unwrap_or(UsageCacheStatus::Unavailable)
}

struct WriteBudget {
    deadline: Instant,
    cancel: CancellationToken,
}

impl WriteBudget {
    fn check(&self) -> Option<()> {
        (!self.cancel.is_cancelled() && Instant::now() < self.deadline).then_some(())
    }
}

fn persist(state_dir: &Path, entry: &Entry, budget: &WriteBudget) -> Option<UsageCacheStatus> {
    budget.check()?;
    let encoded = serde_json::to_vec(entry).ok()?;
    if encoded.len() >= MAX_BYTES || !state_dir.is_absolute() {
        return None;
    }
    budget.check()?;
    let root = Root::open(state_dir, true, None).ok()?;
    let info = root.stat_at("").ok()?.info;
    check_owner_policy(&info, &PRIVATE_ROOT, current_euid()).ok()?;
    let (_lock, lock_info) = lock(&root, budget)?;
    let before = snapshot_stat(&root)?;
    let bytes = if before.is_some() {
        root.read_file_checked(SNAPSHOT, MAX_BYTES as u64, &PRIVATE_FILE)
            .ok()?
    } else {
        Vec::new()
    };
    let updated = retained_snapshot(&bytes, &encoded, entry.recorded_at_micros, budget)?;
    if snapshot_stat(&root)? != before || root.stat_at(LOCK).ok()? != lock_info {
        return None;
    }
    budget.check()?;
    root.write_atomic(SNAPSHOT, &updated, 0o600).ok()?;
    Some(entry.telemetry_status)
}

fn snapshot_stat(root: &Root) -> Option<Option<StatInfo>> {
    match root.stat_at(SNAPSHOT) {
        Ok(stat) => Some(Some(stat)),
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
            Some(None)
        }
        Err(_) => None,
    }
}

fn lock(root: &Root, budget: &WriteBudget) -> Option<(LockFile, StatInfo)> {
    let start = Instant::now();
    let (file, info) = loop {
        budget.check()?;
        match root.open_lock_file(LOCK, 0o600) {
            Ok(opened) => break opened,
            // The first lock creation may transiently report ENOENT on macOS.
            Err(FsafeError::Io { source, .. })
                if source.kind() == io::ErrorKind::NotFound && start.elapsed() < LOCK_WAIT =>
            {
                thread::sleep(LOCK_POLL);
            }
            Err(_) => return None,
        }
    };
    check_owner_policy(&info, &PRIVATE_FILE, current_euid()).ok()?;
    let lock = LockFile::from_file(file);
    loop {
        budget.check()?;
        if lock.try_lock(LockMode::Exclusive).ok()? {
            break;
        }
        if start.elapsed() >= LOCK_WAIT {
            return None;
        }
        thread::sleep(LOCK_POLL);
    }
    let stat = root.stat_at(LOCK).ok()?;
    check_owner_policy(&stat.info, &PRIVATE_FILE, current_euid()).ok()?;
    (stat.info.identity == info.identity).then_some((lock, stat))
}

fn retained_snapshot(
    previous: &[u8],
    newest: &[u8],
    recorded_at: i64,
    budget: &WriteBudget,
) -> Option<Vec<u8>> {
    let cutoff = recorded_at.saturating_sub(TTL_MICROS);
    // A small backwards clock correction must not discard recent observations.
    let future_cutoff = recorded_at.saturating_add(FUTURE_SKEW_MICROS);
    let mut rows = Vec::new();
    if !previous.is_empty() {
        for line in previous.strip_suffix(b"\n")?.split(|byte| *byte == b'\n') {
            budget.check()?;
            let old: Entry = serde_json::from_slice(line).ok()?;
            if !old.valid() {
                return None;
            }
            if old.recorded_at_micros > cutoff && old.recorded_at_micros <= future_cutoff {
                rows.push((old.recorded_at_micros, line, false));
            }
        }
    }
    rows.push((recorded_at, newest, true));
    rows.sort_by_key(|(timestamp, _, _)| *timestamp);
    let total: usize = rows.iter().map(|(_, line, _)| line.len() + 1).sum();
    let mut keep_bytes = total;
    let mut first = 0;
    while keep_bytes > MAX_BYTES {
        let (_, line, new) = rows[first];
        if new {
            return None;
        }
        first += 1;
        keep_bytes -= line.len() + 1;
    }
    let mut output = Vec::with_capacity(keep_bytes);
    for (_, row, _) in &rows[first..] {
        output.extend_from_slice(row);
        output.push(b'\n');
    }
    Some(output)
}
