//! Cutover policy checks and their explicit exceptions.
mod apple;
mod unsafe_set;
mod wording;

use crate::ArchViolation;
use serde::Deserialize;
use std::{
    fs,
    path::{Path, PathBuf},
};

/// File-scoped, justified exceptions to the legacy namespace rule.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct PolicyAllowlist {
    /// Explicit legacy word exceptions.
    #[serde(default)]
    pub entries: Vec<PolicyEntry>,
    /// The exact expected unsafe-code deny set.
    #[serde(default, rename = "unsafe")]
    pub unsafe_policy: UnsafePolicy,
}

/// A justified exception for one word in one file.
#[derive(Clone, Debug, Deserialize)]
pub struct PolicyEntry {
    /// Root-relative source path.
    pub path: PathBuf,
    /// Legacy word permitted in that file.
    pub word: String,
    /// Why this occurrence is permitted.
    pub reason: String,
    /// Governing decision.
    pub decision: String,
}

/// Recorded unsafe-code deny set and absent packages.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct UnsafePolicy {
    /// Packages expected to use deny.
    pub expected: Vec<String>,
    /// Named packages absent from the workspace.
    pub absent: Vec<String>,
    /// Explanation for the recorded set.
    pub reason: String,
}

impl PolicyAllowlist {
    /// Load the policy allowlist from the workspace.
    pub fn load(root: &Path) -> anyhow::Result<Self> {
        Ok(toml::from_str(&fs::read_to_string(
            root.join("testdata/audit/policy-allowlist.toml"),
        )?)?)
    }
}

/// Check cutover wording, namespace, Apple, and unsafe-code policies.
pub fn check_cutover_policy(
    root: &Path,
    allow: &PolicyAllowlist,
) -> anyhow::Result<Vec<ArchViolation>> {
    let mut out = wording::check(root, allow)?;
    out.extend(apple::check(root)?);
    out.extend(unsafe_set::check(root, &allow.unsafe_policy)?);
    Ok(out)
}

fn files(path: &Path, out: &mut Vec<PathBuf>) -> anyhow::Result<()> {
    if !path.exists() {
        return Ok(());
    }
    if path.is_file() {
        out.push(path.to_path_buf());
        return Ok(());
    }
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        if !entry.file_type()?.is_symlink() {
            files(&entry.path(), out)?;
        }
    }
    Ok(())
}
