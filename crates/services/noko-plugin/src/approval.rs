//! Release-bound execution approval data. Callers must derive verified identities
//! from an authenticated installation record, never from an untrusted request.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Identity covered by publisher metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReleaseId {
    pub registry: String,
    pub plugin: String,
    pub version: String,
    pub target: String,
    pub artifact_sha256: String,
}

/// Execution privilege granted for a release.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalKind {
    Unsandboxed,
    Egress,
}

/// A receipt has effect only when the verified installation and tree still match.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApprovalReceipt {
    pub release_id: ReleaseId,
    pub installed_dir_digest: String,
    pub approved_at: DateTime<Utc>,
    pub kind: ApprovalKind,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub egress_hosts: Vec<String>,
}

impl ApprovalReceipt {
    /// Match an authenticated user-scope installed identity and a freshly computed digest.
    /// No value may be supplied for linked, project, or unverified installations.
    #[must_use]
    pub fn matches_installation(
        &self,
        verified_release: Option<&ReleaseId>,
        installed_dir_digest: &str,
        kind: &ApprovalKind,
    ) -> bool {
        let valid_digest =
            |value: &str| value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit());
        verified_release == Some(&self.release_id)
            && valid_digest(&self.release_id.artifact_sha256)
            && valid_digest(&self.installed_dir_digest)
            && self.installed_dir_digest == installed_dir_digest
            && &self.kind == kind
            && match self.kind {
                ApprovalKind::Unsandboxed => self.egress_hosts.is_empty(),
                ApprovalKind::Egress => !self.egress_hosts.is_empty(),
            }
    }
}

/// Installation identity recorded after a signed catalog release is materialized.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VerifiedInstallation {
    pub release_id: ReleaseId,
    pub signature_sha256: String,
    pub installed_dir_digest: String,
    pub record: crate::registry::PluginRecord,
}

/// Compute a deterministic digest of a tree, rejecting links and special files.
pub fn installed_dir_digest(path: &std::path::Path) -> Result<String, String> {
    tree_digest(path, true)
}

/// Compute a content-only tree digest for comparing a verified archive with its sealed copy.
pub fn installed_content_digest(path: &std::path::Path) -> Result<String, String> {
    tree_digest(path, false)
}

fn tree_digest(path: &std::path::Path, include_mode: bool) -> Result<String, String> {
    use noko_fsafe::{FileKind, Root};
    let root = Root::open(path, true, None).map_err(|e| e.to_string())?;
    let mut entries = root.inventory().map_err(|e| e.to_string())?;
    entries.sort_by(|a, b| a.path.cmp(&b.path));
    let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
    for entry in &entries {
        let info = entry.info;
        if info.uid != noko_fsafe::current_euid() || info.mode & 0o022 != 0 {
            return Err("unsafe installed tree ownership or permissions".into());
        }
        digest.update(&(entry.path.len() as u64).to_be_bytes());
        digest.update(entry.path.as_bytes());
        if include_mode {
            digest.update(&(info.mode & 0o777).to_be_bytes());
        }
        match info.kind {
            FileKind::Directory => digest.update(b"d"),
            FileKind::Regular if info.nlink == 1 && info.size <= 256 * 1024 * 1024 => {
                digest.update(b"f");
                let bytes = root
                    .read_file_at_identity(&entry.path, 256 * 1024 * 1024, info.identity)
                    .map_err(|e| e.to_string())?;
                digest.update(&(bytes.len() as u64).to_be_bytes());
                digest.update(&bytes);
            }
            _ => return Err("unsafe installed tree entry".into()),
        }
    }
    let mut after = root.inventory().map_err(|e| e.to_string())?;
    after.sort_by(|a, b| a.path.cmp(&b.path));
    if after != entries {
        return Err("installed tree changed during digest".into());
    }
    root.require_identity().map_err(|e| e.to_string())?;
    Ok(digest
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

/// Read a private verified-installation sidecar.
pub fn read_verified_installation(path: &std::path::Path) -> Result<VerifiedInstallation, String> {
    let bytes = noko_fsafe::read_private(
        path,
        1024 * 1024,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    )
    .map_err(|e| e.to_string())?;
    serde_json::from_slice(&bytes).map_err(|e| e.to_string())
}

/// Atomically write an owner-only verified-installation sidecar.
pub fn write_verified_installation(
    path: &std::path::Path,
    value: &VerifiedInstallation,
) -> Result<(), String> {
    let parent = path.parent().ok_or("invalid installation path")?;
    noko_fsafe::ensure_private_dir(parent, &noko_fsafe::PrivateDirOptions::default())
        .map_err(|e| e.to_string())?;
    if path.exists() {
        let _ = read_verified_installation(path)?;
    }
    let bytes = serde_json::to_vec(value).map_err(|e| e.to_string())?;
    noko_fsafe::write_private(path, &bytes).map_err(|e| e.to_string())
}

fn receipt_key(kind: &ApprovalKind) -> &'static str {
    match kind {
        ApprovalKind::Unsandboxed => "unsandboxed_releases",
        ApprovalKind::Egress => "egress_releases",
    }
}

fn config_document(path: &std::path::Path) -> Result<toml::Value, String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(toml::Value::Table(Default::default()));
        }
        Err(e) => return Err(e.to_string()),
        Ok(_) => {}
    }
    let bytes = noko_fsafe::read_private(
        path,
        1024 * 1024,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    )
    .map_err(|e| e.to_string())?;
    std::str::from_utf8(&bytes)
        .map_err(|e| e.to_string())?
        .parse()
        .map_err(|e: toml::de::Error| e.to_string())
}

/// Read receipts from a private user configuration file.
pub fn read_receipts(
    path: &std::path::Path,
    kind: &ApprovalKind,
) -> Result<Vec<ApprovalReceipt>, String> {
    let root = config_document(path)?;
    let Some(value) = root
        .get("plugin")
        .and_then(|v| v.get("exec"))
        .and_then(|v| v.get(receipt_key(kind)))
    else {
        return Ok(Vec::new());
    };
    value
        .clone()
        .try_into()
        .map_err(|e: toml::de::Error| e.to_string())
}

/// Atomically replace receipts in a private user configuration file under its lock.
pub fn write_receipt(
    path: &std::path::Path,
    kind: &ApprovalKind,
    release: &str,
    receipt: Option<ApprovalReceipt>,
) -> Result<(), String> {
    let parent = path.parent().ok_or("invalid configuration path")?;
    noko_fsafe::ensure_private_dir(parent, &noko_fsafe::PrivateDirOptions::default())
        .map_err(|e| e.to_string())?;
    let lock = noko_flock::LockFile::open(&parent.join(".plugin-config.lock"))
        .map_err(|e| e.to_string())?;
    lock.lock(noko_flock::LockMode::Exclusive)
        .map_err(|e| e.to_string())?;
    let mut root = config_document(path)?;
    let table = root.as_table_mut().ok_or("invalid configuration")?;
    let plugin = table
        .entry("plugin")
        .or_insert_with(|| toml::Value::Table(Default::default()))
        .as_table_mut()
        .ok_or("invalid plugin configuration")?;
    let exec = plugin
        .entry("exec")
        .or_insert_with(|| toml::Value::Table(Default::default()))
        .as_table_mut()
        .ok_or("invalid exec configuration")?;
    let values = exec
        .entry(receipt_key(kind))
        .or_insert_with(|| toml::Value::Array(Vec::new()))
        .as_array_mut()
        .ok_or("invalid receipt table")?;
    values.retain(|v| {
        if v.as_str() == Some(release) {
            return false;
        }
        match v.clone().try_into::<ApprovalReceipt>() {
            Ok(item) => {
                format!(
                    "{}@{}+sha256:{}",
                    item.release_id.plugin,
                    item.release_id.version,
                    item.release_id.artifact_sha256
                ) != release
            }
            Err(_) => true,
        }
    });
    if let Some(receipt) = receipt {
        if &receipt.kind != kind {
            return Err("receipt kind mismatch".into());
        }
        values.push(toml::Value::try_from(receipt).map_err(|e| e.to_string())?);
    }
    let encoded = toml::to_string(&root).map_err(|e| e.to_string())?;
    noko_fsafe::write_private(path, encoded.as_bytes()).map_err(|e| e.to_string())
}
