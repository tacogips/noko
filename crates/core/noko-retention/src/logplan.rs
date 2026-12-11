//! Log selection and full metadata revalidation.
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use std::collections::BTreeMap;

/// Minimum time a log must remain untouched before removal.
pub const LOG_GRACE_INTERVAL: i64 = 86_400;

/// One observed log entry.
#[derive(Debug, Clone)]
pub struct LogEntry {
    pub name: String,
    pub stat: StatInfo,
}

/// Constraints for selecting old logs.
#[derive(Debug, Clone, Copy)]
pub struct LogPolicy {
    pub max_age_seconds: Option<u64>,
    pub max_bytes: Option<u64>,
    pub removal_limit: usize,
}

/// A deterministic selection based on a metadata snapshot.
#[derive(Debug)]
pub struct LogRetentionPlan {
    pub selected: Vec<LogEntry>,
    pub before_bytes: u64,
    pub remaining_bytes: u64,
    /// Entries that are never or not yet removable, counted by reason code.
    pub protected: BTreeMap<String, u64>,
    /// More logs matched than the removal limit admits.
    pub work_limit_reached: bool,
}

/// Select regular, non-hidden, unprotected logs in oldest-first order.
pub fn plan_logs(
    mut entries: Vec<LogEntry>,
    policy: LogPolicy,
    now_seconds: i64,
) -> Option<LogRetentionPlan> {
    if policy.removal_limit == 0
        || (policy.max_age_seconds.is_none() && policy.max_bytes.is_none())
        || policy.max_age_seconds == Some(0)
        || policy.max_bytes == Some(0)
    {
        return None;
    }
    let now_ns = i128::from(now_seconds) * 1_000_000_000;
    let grace_ns = i128::from(LOG_GRACE_INTERVAL) * 1_000_000_000;
    let mut protected = BTreeMap::new();
    entries.retain(|e| {
        let excluded = match e.stat.info.kind {
            FileKind::Symlink => Some("symlink"),
            FileKind::Directory | FileKind::Special => Some("notRegularFile"),
            FileKind::Regular => e.name.starts_with('.').then_some("hidden"),
        };
        let reason = excluded
            .or_else(|| (now_ns - e.stat.mtime_ns < grace_ns).then_some("withinGraceWindow"));
        if let Some(reason) = reason {
            *protected.entry(reason.to_owned()).or_default() += 1;
        }
        excluded.is_none()
    });
    let before = entries
        .iter()
        .try_fold(0_u64, |a, e| a.checked_add(e.stat.info.size))?;
    entries.sort_by(|a, b| {
        a.stat
            .mtime_ns
            .cmp(&b.stat.mtime_ns)
            .then_with(|| a.name.cmp(&b.name))
    });
    let mut remaining = before;
    let mut selected = Vec::new();
    let mut work_limit_reached = false;
    for entry in entries {
        let age_ns = now_ns - entry.stat.mtime_ns;
        if age_ns < grace_ns {
            continue;
        }
        let age_match = policy
            .max_age_seconds
            .is_some_and(|age| age_ns >= i128::from(age) * 1_000_000_000);
        let cap_match = policy.max_bytes.is_some_and(|cap| remaining > cap);
        if age_match || cap_match {
            if selected.len() < policy.removal_limit {
                remaining -= entry.stat.info.size;
                selected.push(entry);
            } else {
                work_limit_reached = true;
            }
        }
    }
    Some(LogRetentionPlan {
        selected,
        before_bytes: before,
        remaining_bytes: remaining,
        protected,
        work_limit_reached,
    })
}

/// Unlink only if kind, device, inode, size, and modification time still match.
pub fn unlink_if_unchanged(root: &Root, entry: &LogEntry) -> Result<bool, FsafeError> {
    let current = root.stat_at(&entry.name)?;
    let old = entry.stat;
    if current.info.kind != FileKind::Regular
        || old.info.kind != FileKind::Regular
        || current.info.identity != old.info.identity
        || current.info.size != old.info.size
        || current.mtime_ns != old.mtime_ns
    {
        return Ok(false);
    }
    root.unlink_at(&entry.name)?;
    Ok(true)
}
