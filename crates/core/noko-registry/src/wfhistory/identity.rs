//! Stable identity of the owner of a workflow's history.
use serde::{Deserialize, Serialize};

/// Scope in which a workflow was resolved.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HistoryScope {
    Project,
    User,
    Direct,
}

/// Whether the workflow is authored locally or belongs to an installed package.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HistorySourceKind {
    AuthoredWorkflow,
    InstalledPackage,
}

/// The persisted identity of a workflow history owner.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BundleIdentity {
    pub workflow_id: String,
    pub source_scope: HistoryScope,
    pub source_kind: HistorySourceKind,
    pub workflow_directory: String,
    pub ownership_root: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_directory: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflow_contract_version: Option<String>,
    pub source_mutable: bool,
}

impl BundleIdentity {
    /// Authored contract revisions retain their history owner; packages match exactly.
    #[must_use]
    pub fn shares_history_owner(&self, other: &Self) -> bool {
        if self.source_kind != HistorySourceKind::AuthoredWorkflow
            || other.source_kind != HistorySourceKind::AuthoredWorkflow
        {
            return self == other;
        }
        let mut lhs = self.clone();
        let mut rhs = other.clone();
        lhs.workflow_contract_version = None;
        rhs.workflow_contract_version = None;
        lhs == rhs
    }
}
