//! Riela-compatible retention statistics emitted by `gc --output json`.
use crate::{config::CategoryPolicy, family::ProtectionReason};
use serde::Serialize;
use std::{collections::BTreeMap, path::Path};

/// Largest number of protected families listed in one category.
pub const PROTECTED_FAMILY_LIMIT: usize = 50;

/// Which storage root a report describes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TargetKind {
    User,
    Project,
    Explicit,
}

/// Whether a category's policy can remove data.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum CategoryState {
    KeepForever,
    Active,
    NotConfigured,
}

/// Where a category's effective limits came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum PolicySource {
    #[serde(rename = "configured")]
    Configured,
    #[serde(rename = "default")]
    BuiltInDefault,
    #[serde(rename = "override")]
    Override,
}

/// Limits applied to a category.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PolicySnapshot {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_age_days: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_total_bytes: Option<u64>,
}

/// One family that was not removed, with Riela's reason code.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProtectedFamily {
    pub root_id: String,
    pub reason: String,
}

impl ProtectionReason {
    /// Stable reason code used in retention reports.
    pub fn code(&self) -> &'static str {
        match self {
            Self::KeptWorkflow => "keptWorkflow",
            Self::UnresolvedLineage => "unresolvedLineage",
            Self::RootOutsideScope => "rootOutsideScope",
            Self::NonterminalOrConflictingStatus => "nonterminalOrConflictingStatus",
            Self::UnknownOrFutureTimestamp => "unknownOrFutureTimestamp",
            Self::ActiveLease => "concurrencyLease",
            Self::ActiveWorkTask => "externalRuntimeOwnership",
            Self::PendingHandover => "pendingHandover",
            Self::Pinned(_) => "pinned",
        }
    }
}

/// Statistics for results, messages, or logs in one target.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CategoryReport {
    pub state: CategoryState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub policy_source: Option<PolicySource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub policy: Option<PolicySnapshot>,
    pub selected_count: u64,
    pub removed_count: u64,
    pub selected_bytes: u64,
    pub removed_bytes: u64,
    pub before_bytes: u64,
    pub remaining_bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cap_achieved: Option<bool>,
    pub protected: BTreeMap<String, u64>,
    pub protected_families: Vec<ProtectedFamily>,
    pub pending_cleanup_count: u64,
    pub work_limit_reached: bool,
    pub orphan_session_count: u64,
    /// Durable physical erasure of deleted payloads is still pending.
    #[serde(default, skip_serializing_if = "is_false")]
    pub physical_scrub_pending: bool,
}

fn is_false(value: &bool) -> bool {
    !*value
}

impl CategoryReport {
    /// A category for which no data was examined.
    pub fn inactive(state: CategoryState) -> Self {
        Self {
            state,
            policy_source: None,
            policy: None,
            selected_count: 0,
            removed_count: 0,
            selected_bytes: 0,
            removed_bytes: 0,
            before_bytes: 0,
            remaining_bytes: 0,
            cap_achieved: None,
            protected: BTreeMap::new(),
            protected_families: Vec::new(),
            pending_cleanup_count: 0,
            work_limit_reached: false,
            orphan_session_count: 0,
            physical_scrub_pending: false,
        }
    }

    /// Count every protected family and list a bounded, ordered subset.
    pub fn protect(&mut self, families: &[ProtectedFamily]) {
        for family in families {
            *self.protected.entry(family.reason.clone()).or_default() += 1;
            self.protected_families.push(family.clone());
        }
        self.protected_families
            .sort_by(|a, b| a.root_id.cmp(&b.root_id));
        self.protected_families.truncate(PROTECTED_FAMILY_LIMIT);
    }
}

/// Classify a category policy.
pub fn category_state(policy: &CategoryPolicy) -> CategoryState {
    if policy.keep_forever {
        CategoryState::KeepForever
    } else if policy.max_age_days.is_some() || policy.max_total_bytes.is_some() {
        CategoryState::Active
    } else {
        CategoryState::NotConfigured
    }
}

/// Generated history and receipt entries collected from a target.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GeneratedReport {
    pub removed_entry_count: u64,
    pub removed_bytes: u64,
}

/// Execution locks that no longer belong to a session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OrphanLockReport {
    pub selected_count: u64,
    pub removed_count: u64,
    pub skipped_busy: u64,
}

/// Database space statistics after a live run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReclamationReport {
    pub database: String,
    pub auto_vacuum: String,
    pub action: String,
    pub file_bytes_before: u64,
    pub file_bytes_after: u64,
    pub reclaimed_bytes: u64,
    pub reusable_free_bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
}

fn file_bytes(path: &Path) -> u64 {
    std::fs::symlink_metadata(path).map_or(0, |metadata| metadata.len())
}

/// Operator guidance when deleted payloads still await physical erasure.
pub const PHYSICAL_SCRUB_PENDING_WARNING: &str = "physical scrub pending: close live peers and run quiescent retention or `noko storage compact --apply`";

impl ReclamationReport {
    /// Observe a database after retention without a pending physical scrub.
    pub fn observe(database: &Path, file_bytes_before: u64, vacuum_ran: bool) -> Self {
        Self::observe_with_scrub_pending(database, file_bytes_before, vacuum_ran, false)
    }

    /// Observe a database after retention. `vacuum_ran` states whether the run
    /// issued an incremental vacuum; it is effective only in incremental mode.
    /// A pending physical scrub (durable `pending == 1`) sets the warning.
    pub fn observe_with_scrub_pending(
        database: &Path,
        file_bytes_before: u64,
        vacuum_ran: bool,
        physical_scrub_pending: bool,
    ) -> Self {
        let mut report = Self {
            database: database.display().to_string(),
            auto_vacuum: "unknown".into(),
            action: "none".into(),
            file_bytes_before,
            file_bytes_after: file_bytes(database),
            reclaimed_bytes: 0,
            reusable_free_bytes: 0,
            warning: None,
        };
        report.reclaimed_bytes = file_bytes_before.saturating_sub(report.file_bytes_after);
        if !database.exists() {
            return report;
        }
        match space(database) {
            Ok((mode, free)) => {
                report.auto_vacuum = match mode {
                    0 => "none",
                    1 => "full",
                    2 => "incremental",
                    _ => "unknown",
                }
                .into();
                report.reusable_free_bytes = free;
                if vacuum_ran && mode == 2 {
                    report.action = "incrementalVacuum".into();
                }
            }
            Err(error) => report.warning = Some(error.to_string()),
        }
        if physical_scrub_pending {
            report.warning = Some(PHYSICAL_SCRUB_PENDING_WARNING.into());
        }
        report
    }
}

fn space(database: &Path) -> Result<(i64, u64), noko_sqlitex::turso::SqlitexError> {
    let options = noko_sqlitex::turso::SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        enable_foreign_keys: false,
        require_jsonb: false,
        wait_for_locks: false,
        ..noko_sqlitex::turso::SqliteOptions::read_only_default()
    };
    let db = noko_sqlitex::turso::Database::open(
        database,
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &options,
        tokio_util::sync::CancellationToken::new(),
    )?;
    let pragma = |name: &str| {
        db.connection()
            .query_row(&format!("PRAGMA {name}"), (), |row| row.get::<_, i64>(0))
    };
    let mode = pragma("auto_vacuum")?;
    let free = pragma("freelist_count")?.saturating_mul(pragma("page_size")?);
    Ok((mode, u64::try_from(free).unwrap_or(0)))
}

/// A session-named artifact directory that retention left in place.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SkippedArtifact {
    pub session_id: String,
    pub path: String,
    pub reason: String,
}

/// Retention statistics for one storage target.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetReport {
    pub kind: TargetKind,
    pub root: String,
    pub status: String,
    pub results: CategoryReport,
    pub messages: CategoryReport,
    pub logs: CategoryReport,
    pub generated: GeneratedReport,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orphan_locks: Option<OrphanLockReport>,
    pub reclamation: Vec<ReclamationReport>,
    /// Artifact directories kept because their owner could not be established.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub skipped_artifacts: Vec<SkippedArtifact>,
    pub warnings: Vec<String>,
}
