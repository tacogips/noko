//! Registry-owned descriptions of verified package contents.

use std::path::PathBuf;

/// Package shape after manifest decoding.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PackageKind {
    Workflow,
    Plugin,
    Combined,
}

/// The result of checking the installed tree against its expected digest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IntegrityStatus {
    Verified,
    Mismatch,
    Unverified,
}

/// A workflow made available by a package.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowEntry {
    pub id: String,
    pub path: PathBuf,
}

/// An action and the executable fixed by its plugin manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginActionBinding {
    pub plugin_id: String,
    pub action_name: String,
    pub workflow_ids: Vec<String>,
    pub pinned_executable: PathBuf,
    pub host_scopes: Vec<String>,
}

/// Decoded package data supplied by the package manager to the registry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageManifestView {
    pub name: String,
    pub version: String,
    pub kind: PackageKind,
    pub workflows: Vec<WorkflowEntry>,
    pub integrity: IntegrityStatus,
    pub plugin_actions: Vec<PluginActionBinding>,
}
