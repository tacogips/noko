//! Versioned package lockfile decoding and deterministic emission.
use crate::{
    error::strict_json,
    manifest::{INTEGRITY_FORMAT, ManifestIntegrity, PackageKind, valid_sha256},
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// The current and legacy on-disk lockfile names, in precedence order.
pub const LOCKFILE_NAMES: [&str; 2] = ["noko-lock.json", "riela-lock.json"];
pub(crate) const LOCK_LIMIT: u64 = 16 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LockFile {
    pub lockfile_version: u32,
    pub generated_by: String,
    pub packages: BTreeMap<String, LockEntry>,
}

impl Default for LockFile {
    fn default() -> Self {
        Self {
            lockfile_version: 1,
            generated_by: "noko".into(),
            packages: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LockEntry {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub kind: PackageKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registry: Option<String>,
    /// Registry or repository branch the package was acquired with, if one was
    /// selected. Absent entries serialize exactly as they did without the field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub integrity: Option<ManifestIntegrity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum_algorithm: Option<String>,
    pub source: LockSource,
    #[serde(default)]
    pub dependencies: Vec<String>,
    #[serde(default, alias = "addons")]
    pub plugins: Vec<LockPlugin>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LockSource {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_revision: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_digest_algorithm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_digest: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LockPlugin {
    pub name: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content_digest: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum LockfileError {
    #[error("invalid lockfile: {0}")]
    Invalid(String),
    #[error("lockfile serialization: {0}")]
    Json(#[from] serde_json::Error),
}

impl LockFile {
    /// Decode either current or legacy v1 data without upgrading its trust.
    pub fn decode(bytes: &[u8]) -> Result<Self, LockfileError> {
        let value = strict_json(bytes).map_err(|e| LockfileError::Invalid(e.to_string()))?;
        let lock: Self = serde_json::from_value(value)?;
        if lock.lockfile_version != 1
            || lock
                .packages
                .iter()
                .any(|(name, entry)| name != &entry.name)
        {
            return Err(LockfileError::Invalid(
                "unsupported version or mismatched package name".into(),
            ));
        }
        Ok(lock)
    }

    /// Produce current, stable JSON, normalizing array order and generator.
    pub fn canonical_bytes(&self) -> Result<Vec<u8>, LockfileError> {
        if self.lockfile_version != 1
            || self
                .packages
                .iter()
                .any(|(name, entry)| name != &entry.name)
        {
            return Err(LockfileError::Invalid(
                "unsupported version or mismatched package name".into(),
            ));
        }
        let mut current = self.clone();
        for entry in current.packages.values_mut() {
            entry.source.kind = match entry.source.kind.as_str() {
                "Archive" | "archive" => "Archive",
                "Source" | "source" => "Source",
                "Registry" | "registry" => "Registry",
                "Installed" | "installed" => "Installed",
                "GitHub" | "github" => "GitHub",
                _ => {
                    return Err(LockfileError::Invalid(format!(
                        "unsupported lock source kind for {}: {}",
                        entry.name, entry.source.kind
                    )));
                }
            }
            .into();
        }
        current.generated_by = "noko".into();
        for entry in current.packages.values_mut() {
            entry.dependencies.sort();
            entry.plugins.sort();
        }
        let mut value = serde_json::to_value(current)?;
        value.sort_all_objects();
        Ok(serde_json::to_vec(&value)?)
    }
}

impl LockEntry {
    /// Return only an explicitly pinned, correctly formatted v1 digest.
    pub fn trusted_digest(&self) -> Result<&str, LockfileError> {
        let integrity = self
            .integrity
            .as_ref()
            .ok_or_else(|| LockfileError::Invalid("missing pinned integrity".into()))?;
        if integrity.algorithm != "sha256"
            || integrity.format.as_deref() != Some(INTEGRITY_FORMAT)
            || !valid_sha256(&integrity.digest)
            || integrity
                .digest
                .bytes()
                .any(|byte| byte.is_ascii_uppercase())
        {
            return Err(LockfileError::Invalid("invalid pinned integrity".into()));
        }
        Ok(&integrity.digest)
    }
    /// Compare a freshly computed digest against the independently pinned value.
    pub fn verify_digest(&self, actual: &str) -> Result<(), LockfileError> {
        if self.trusted_digest()? != actual {
            return Err(LockfileError::Invalid(format!(
                "package ci lock mismatch for {}",
                self.name
            )));
        }
        Ok(())
    }
}
