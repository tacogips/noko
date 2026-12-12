//! Core types for the generation-15 SQLite workflow catalog.
#![forbid(unsafe_code)]

use std::{fmt, path::PathBuf};

use noko_session::store::StoreError;
use noko_workflow::validate::ValidationIssue;
use serde::{Deserialize, Serialize};

/// Origin of a workflow row in the SQLite catalog.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WorkflowSourceKind {
    User,
    Package,
}

impl WorkflowSourceKind {
    /// Wire/SQLite representation (`"user"` or `"package"`).
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Package => "package",
        }
    }

    /// Parse from the SQLite column representation.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "user" => Some(Self::User),
            "package" => Some(Self::Package),
            _ => None,
        }
    }
}

/// Installation scope of a package-owned workflow.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PackageScope {
    User,
    Project,
}

impl PackageScope {
    /// Wire/SQLite representation (`"user"` or `"project"`).
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Project => "project",
        }
    }

    /// Parse from the SQLite column representation.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "user" => Some(Self::User),
            "project" => Some(Self::Project),
            _ => None,
        }
    }
}

/// Scoped package owner identity (`(scope, store_root, package_name)` + optional version).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PackageOwner {
    pub scope: PackageScope,
    pub store_root: String,
    pub package_name: String,
    pub package_version: Option<String>,
}

impl PackageOwner {
    /// Whether two package owners share the same scoped ownership identity
    /// `(scope, store_root, package_name)`, ignoring package version.
    #[must_use]
    pub fn same_identity(&self, other: &Self) -> bool {
        self.scope == other.scope
            && self.store_root == other.store_root
            && self.package_name == other.package_name
    }
}

/// Owner of a workflow row.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum WorkflowOwner {
    User,
    Package(PackageOwner),
}

/// Kind of a persisted bundle-local workflow asset.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AssetKind {
    File,
    Dir,
}

impl AssetKind {
    /// Wire/SQLite representation (`"file"` or `"dir"`).
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::File => "file",
            Self::Dir => "dir",
        }
    }

    /// Parse from the SQLite column representation.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "file" => Some(Self::File),
            "dir" => Some(Self::Dir),
            _ => None,
        }
    }
}

/// One bundle-local file or directory asset persisted alongside a workflow revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowAsset {
    pub relative_path: String,
    pub kind: AssetKind,
    pub is_executable: bool,
    pub sha256: Option<String>,
    pub content: Option<Vec<u8>>,
}

impl WorkflowAsset {
    /// Construct a file asset, computing its lowercase 64-hex SHA-256 digest.
    #[must_use]
    pub fn file(relative_path: impl Into<String>, content: Vec<u8>, is_executable: bool) -> Self {
        let sha256 = super::admission::sha256_hex(&content);
        Self {
            relative_path: relative_path.into(),
            kind: AssetKind::File,
            is_executable,
            sha256: Some(sha256),
            content: Some(content),
        }
    }

    /// Construct a directory asset (preserves empty directories such as `image/`).
    #[must_use]
    pub fn dir(relative_path: impl Into<String>) -> Self {
        Self {
            relative_path: relative_path.into(),
            kind: AssetKind::Dir,
            is_executable: false,
            sha256: None,
            content: None,
        }
    }
}

/// Output of `admit_workflow`, ready to persist into `workflows` / `workflow_assets`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdmittedWorkflow {
    pub id: String,
    pub definition_json: String,
    pub payloads_json: String,
    pub digest: String,
    pub assets: Vec<WorkflowAsset>,
}

/// Caller project and scope context for visibility filtering.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CallerVisibility {
    pub project_store_root: Option<String>,
    pub requested_scope: Option<PackageScope>,
}

/// Filter options for listing caller-visible workflows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WorkflowListFilter {
    pub visibility: CallerVisibility,
    pub source_kind: Option<WorkflowSourceKind>,
    pub package_name: Option<String>,
    pub active: Option<bool>,
    pub query: Option<String>,
}

/// Persisted row in `workflows` (or `temp.ephemeral_workflows`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowRecord {
    pub id: String,
    pub definition_json: String,
    pub payloads_json: String,
    pub digest: String,
    pub source_kind: WorkflowSourceKind,
    pub source_scope: Option<PackageScope>,
    pub source_store_root: Option<String>,
    pub source_package: Option<String>,
    pub source_package_version: Option<String>,
    pub active: bool,
    pub revision: i64,
    pub created_at: String,
    pub updated_at: String,
}

impl WorkflowRecord {
    /// Extract the scoped package owner when `source_kind == WorkflowSourceKind::Package`.
    #[must_use]
    pub fn package_owner(&self) -> Option<PackageOwner> {
        if self.source_kind != WorkflowSourceKind::Package {
            return None;
        }
        Some(PackageOwner {
            scope: self.source_scope?,
            store_root: self.source_store_root.clone()?,
            package_name: self.source_package.clone()?,
            package_version: self.source_package_version.clone(),
        })
    }

    /// Enforce scoped caller visibility per D39 §4.3.
    #[must_use]
    pub fn is_visible_to(&self, caller: &CallerVisibility) -> bool {
        match self.source_kind {
            WorkflowSourceKind::User => caller.requested_scope.is_none(),
            WorkflowSourceKind::Package => match self.source_scope {
                Some(PackageScope::User) => {
                    caller.requested_scope.is_none()
                        || caller.requested_scope == Some(PackageScope::User)
                }
                Some(PackageScope::Project) => {
                    (caller.requested_scope.is_none()
                        || caller.requested_scope == Some(PackageScope::Project))
                        && self.source_store_root.is_some()
                        && self.source_store_root == caller.project_store_root
                }
                None => false,
            },
        }
    }
}

/// Active transaction claim row in `workflow_id_claims`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowClaim {
    pub workflow_id: String,
    pub claim_tx_id: String,
    pub source_scope: PackageScope,
    pub store_root: String,
    pub package_name: String,
    pub created_at: String,
}

/// Package sync operation kind determining ownership preflight rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PackageSyncOperation {
    Install { overwrite: bool },
    Update,
    Remove,
}

/// One pre-admitted workflow entry inside a staged sync batch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StagedSyncWorkflow {
    pub id: String,
    pub definition_json: String,
    pub payloads_json: String,
    pub digest: String,
    pub owner: PackageOwner,
}

/// Exact pre-admitted batch serialized into `staged_sync_batches.batch_json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StagedSyncBatch {
    pub sync_tx_id: String,
    pub store_scope: PackageScope,
    pub store_root: String,
    pub package_name: String,
    pub after_lock_digest: String,
    pub upserts: Vec<StagedSyncWorkflow>,
    pub deletes: Vec<String>,
}

/// Result returned by `preflight_claim_and_stage_batch` for persisting into `.pkg-txn.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreparedSyncBatch {
    pub sync_tx_id: String,
    pub target_db_authority_id: String,
    pub intent_digest: String,
    pub batch: StagedSyncBatch,
}

/// Row in `package_sync_state`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PackageSyncState {
    pub store_scope: PackageScope,
    pub store_root: String,
    pub lock_digest: String,
    pub last_sync_tx_id: String,
    pub last_intent_digest: String,
    pub synced_at: String,
}

/// Summary returned by `reconcile_verified_store_sync`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReconcileSyncSummary {
    pub inserted: usize,
    pub updated: usize,
    pub unchanged: usize,
    pub pruned: usize,
}

/// Authority and canonical path binding carried in `.pkg-txn.json` for recovery.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecoveryAuthorityBinding {
    pub target_db_path: PathBuf,
    pub target_db_authority_id: String,
}

/// Details of a failed Stage 1/2/3 recovery authority verification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthorityMismatchDetails {
    pub expected_authority_id: String,
    pub expected_db_path: PathBuf,
    pub actual_authority_id: Option<String>,
    pub actual_db_path: PathBuf,
    pub reason: String,
}

/// Typed errors returned by the SQLite workflow catalog.
#[derive(Debug)]
pub enum WorkflowCatalogError {
    InvalidWorkflowId(String),
    InvalidAssetPath(String),
    InvalidAsset(String),
    InvalidOwner(String),
    InvalidJson(String),
    NotCompactJson(String),
    ValidationFailed(Vec<ValidationIssue>),
    WorkflowAlreadyExists {
        id: String,
    },
    OwnershipConflict {
        id: String,
        reason: String,
    },
    PackageWorkflowConflict {
        id: String,
        existing_owner: Box<PackageOwner>,
    },
    WorkflowIdClaimed {
        claim: Box<WorkflowClaim>,
    },
    DatabaseAuthorityMismatch(Box<AuthorityMismatchDetails>),
    StagedBatchMissing {
        sync_tx_id: String,
    },
    StagedBatchDigestMismatch {
        sync_tx_id: String,
        expected: String,
        actual: String,
    },
    NotFound {
        id: String,
    },
    RevisionMismatch {
        id: String,
        expected: i64,
        actual: i64,
    },
    PinnedByActiveSession {
        id: String,
    },
    Store(StoreError),
}

impl fmt::Display for WorkflowCatalogError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidWorkflowId(id) => write!(f, "invalid workflow id: {id:?}"),
            Self::InvalidAssetPath(path) => write!(f, "invalid workflow asset path: {path:?}"),
            Self::InvalidAsset(msg) => write!(f, "invalid workflow asset: {msg}"),
            Self::InvalidOwner(msg) => write!(f, "invalid workflow owner: {msg}"),
            Self::InvalidJson(msg) => write!(f, "invalid workflow json: {msg}"),
            Self::NotCompactJson(msg) => write!(f, "workflow json is not compact: {msg}"),
            Self::ValidationFailed(issues) => {
                let details = issues
                    .iter()
                    .map(|issue| format!("{} ({}): {}", issue.code, issue.path, issue.message))
                    .collect::<Vec<_>>()
                    .join("; ");
                write!(
                    f,
                    "workflow validation failed with {} issue(s): {details}",
                    issues.len()
                )
            }
            Self::WorkflowAlreadyExists { id } => write!(f, "workflow '{id}' already exists"),
            Self::OwnershipConflict { id, reason } => {
                write!(f, "ownership conflict for workflow '{id}': {reason}")
            }
            Self::PackageWorkflowConflict { id, existing_owner } => write!(
                f,
                "workflow '{id}' is already owned by package '{}' in {} store '{}'",
                existing_owner.package_name,
                existing_owner.scope.as_str(),
                existing_owner.store_root
            ),
            Self::WorkflowIdClaimed { claim } => write!(
                f,
                "workflow '{}' is claimed by pending package transaction '{}' ({} store '{}', package '{}')",
                claim.workflow_id,
                claim.claim_tx_id,
                claim.source_scope.as_str(),
                claim.store_root,
                claim.package_name
            ),
            Self::DatabaseAuthorityMismatch(details) => write!(
                f,
                "database authority mismatch ({}): expected authority '{}' at '{}', observed {:?} at '{}'",
                details.reason,
                details.expected_authority_id,
                details.expected_db_path.display(),
                details.actual_authority_id,
                details.actual_db_path.display()
            ),
            Self::StagedBatchMissing { sync_tx_id } => {
                write!(f, "staged sync batch '{sync_tx_id}' is missing")
            }
            Self::StagedBatchDigestMismatch {
                sync_tx_id,
                expected,
                actual,
            } => write!(
                f,
                "staged sync batch '{sync_tx_id}' intent digest mismatch: expected {expected}, actual {actual}"
            ),
            Self::NotFound { id } => write!(f, "workflow '{id}' not found"),
            Self::RevisionMismatch {
                id,
                expected,
                actual,
            } => write!(
                f,
                "revision mismatch for workflow '{id}': expected {expected}, actual {actual}"
            ),
            Self::PinnedByActiveSession { id } => {
                write!(f, "workflow '{id}' is pinned by an active session")
            }
            Self::Store(err) => write!(f, "sqlite store error: {err}"),
        }
    }
}

impl std::error::Error for WorkflowCatalogError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Store(err) => Some(err),
            _ => None,
        }
    }
}

impl From<StoreError> for WorkflowCatalogError {
    fn from(value: StoreError) -> Self {
        Self::Store(value)
    }
}
