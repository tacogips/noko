use std::{
    collections::BTreeMap,
    fmt,
    path::{Component, Path, PathBuf},
};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use url::Url;

use super::RegistryError;
use crate::manifest::PluginId;

const MAX_SOURCE_BYTES: usize = 4096;
const MAX_PATH_BYTES: usize = 4096;

/// How the plugin's files are made available to the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PluginSource {
    /// An immutable copy in the host's installed directory.
    Installed,
    /// An owner-managed source directory that remains outside host storage.
    Linked,
}

/// SHA-256 of the admitted manifest bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct ManifestDigest([u8; 32]);

impl ManifestDigest {
    /// Hash the bytes exactly as admitted from the plugin source.
    pub fn of(bytes: &[u8]) -> Self {
        let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
        let mut output = [0; 32];
        output.copy_from_slice(digest.as_ref());
        Self(output)
    }

    /// Construct a digest from a SHA-256 value computed from a pinned executable.
    pub fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    /// Return the raw SHA-256 bytes.
    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

impl TryFrom<String> for ManifestDigest {
    type Error = RegistryError;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        if value.len() != 64
            || !value
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        {
            return Err(RegistryError::InvalidRecord);
        }
        let mut digest = [0; 32];
        for (index, byte) in digest.iter_mut().enumerate() {
            let offset = index * 2;
            *byte = u8::from_str_radix(&value[offset..offset + 2], 16)
                .map_err(|_| RegistryError::InvalidRecord)?;
        }
        Ok(Self(digest))
    }
}

impl From<ManifestDigest> for String {
    fn from(value: ManifestDigest) -> Self {
        value.to_string()
    }
}

impl fmt::Display for ManifestDigest {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in self.0 {
            write!(formatter, "{byte:02x}")?;
        }
        Ok(())
    }
}

/// Owner-assigned maximum plugin privilege.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum PluginTrustTier {
    Read,
    Write,
    #[serde(alias = "Admin")]
    Emit,
}

fn is_false(value: &bool) -> bool {
    !value
}

/// Persistent metadata for one admitted plugin.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PluginRecord {
    enabled: bool,
    #[serde(default)]
    binary_digests: BTreeMap<PathBuf, ManifestDigest>,
    #[serde(default)]
    trust_tier: Option<PluginTrustTier>,
    #[serde(default, skip_serializing_if = "is_false")]
    trust_tier_migrated: bool,
    id: PluginId,
    installed_at: DateTime<Utc>,
    manifest_digest: ManifestDigest,
    root_path: PathBuf,
    source_kind: PluginSource,
    source_uri: Url,
    updated_at: DateTime<Utc>,
}

impl PluginRecord {
    /// Construct an installed record bound to the store's canonical installed path.
    pub fn installed(
        id: PluginId,
        store_root: &Path,
        source_uri: Url,
        when: DateTime<Utc>,
        manifest_digest: ManifestDigest,
    ) -> Result<Self, RegistryError> {
        validate_absolute_path(store_root)?;
        let root_path = installed_path(store_root, &id);
        let record = Self {
            enabled: true,
            binary_digests: BTreeMap::new(),
            trust_tier: None,
            trust_tier_migrated: false,
            id,
            installed_at: when,
            manifest_digest,
            root_path,
            source_kind: PluginSource::Installed,
            source_uri,
            updated_at: when,
        };
        record.validate_in(store_root)?;
        Ok(record)
    }

    /// Construct a linked record pointing to the exact same directory as its file URI.
    pub fn linked(
        id: PluginId,
        root_path: PathBuf,
        when: DateTime<Utc>,
        manifest_digest: ManifestDigest,
    ) -> Result<Self, RegistryError> {
        validate_absolute_path(&root_path)?;
        let source_uri =
            Url::from_file_path(&root_path).map_err(|_| RegistryError::InvalidRecord)?;
        validate_source(&source_uri)?;
        Ok(Self {
            enabled: true,
            binary_digests: BTreeMap::new(),
            trust_tier: None,
            trust_tier_migrated: false,
            id,
            installed_at: when,
            manifest_digest,
            root_path,
            source_kind: PluginSource::Linked,
            source_uri,
            updated_at: when,
        })
    }

    /// Bind an owner-admitted plugin to the exact executable contents and trust tier.
    pub fn set_binary_policy(
        &mut self,
        tier: PluginTrustTier,
        digests: BTreeMap<PathBuf, ManifestDigest>,
    ) {
        self.trust_tier = Some(tier);
        self.binary_digests = digests;
    }

    /// Mark a pre-tier record migrated from its previously admitted scopes.
    pub fn mark_trust_tier_migrated(&mut self) {
        self.trust_tier_migrated = true;
    }

    /// Acknowledge the migration notice after informing the owner.
    pub fn clear_trust_tier_migrated(&mut self) {
        self.trust_tier_migrated = false;
    }

    /// Whether this record was migrated from a pre-tier registration.
    pub fn trust_tier_migrated(&self) -> bool {
        self.trust_tier_migrated
    }

    /// Return the owner-assigned tier, if this record has been bound.
    pub fn trust_tier(&self) -> Option<PluginTrustTier> {
        self.trust_tier
    }

    /// Return the digest recorded for an admitted executable.
    pub fn binary_digest(&self, path: &Path) -> Option<ManifestDigest> {
        self.binary_digests.get(path).copied()
    }

    pub(crate) fn matches_binary_digests(
        &self,
        digests: &BTreeMap<PathBuf, ManifestDigest>,
    ) -> bool {
        self.binary_digests == *digests
    }

    /// Plugin storage and registration identifier.
    pub fn id(&self) -> &PluginId {
        &self.id
    }

    /// Installed or linked source.
    pub fn source_kind(&self) -> PluginSource {
        self.source_kind
    }

    /// URI recording where the plugin was obtained.
    pub fn source_uri(&self) -> &Url {
        &self.source_uri
    }

    /// Absolute recorded plugin root. Opening it securely is a lifecycle operation.
    pub fn root_path(&self) -> &Path {
        &self.root_path
    }

    /// Whether the plugin may participate in resolution.
    pub fn enabled(&self) -> bool {
        self.enabled
    }

    /// Original registration timestamp.
    pub fn installed_at(&self) -> DateTime<Utc> {
        self.installed_at
    }

    /// Timestamp of the most recent metadata change.
    pub fn updated_at(&self) -> DateTime<Utc> {
        self.updated_at
    }

    /// Digest of the currently admitted manifest bytes.
    pub fn manifest_digest(&self) -> ManifestDigest {
        self.manifest_digest
    }

    /// Record an owner enable or disable change.
    pub fn set_enabled(&mut self, enabled: bool, when: DateTime<Utc>) -> Result<(), RegistryError> {
        if self.enabled != enabled {
            self.advance_timestamp(when)?;
            self.enabled = enabled;
        }
        Ok(())
    }

    /// Record a successful installed-source refresh, retaining the original registration data.
    pub fn refresh_installed(
        &mut self,
        source_uri: Url,
        manifest_digest: ManifestDigest,
        when: DateTime<Utc>,
    ) -> Result<(), RegistryError> {
        if self.source_kind != PluginSource::Installed {
            return Err(RegistryError::InvalidRecord);
        }
        validate_source(&source_uri)?;
        self.advance_timestamp(when)?;
        self.source_uri = source_uri;
        self.manifest_digest = manifest_digest;
        Ok(())
    }

    pub(super) fn validate_in(&self, store_root: &Path) -> Result<(), RegistryError> {
        validate_absolute_path(&self.root_path)?;
        validate_source(&self.source_uri)?;
        if self.updated_at < self.installed_at {
            return Err(RegistryError::InvalidRecord);
        }
        match self.source_kind {
            PluginSource::Installed if self.root_path == installed_path(store_root, &self.id) => {
                Ok(())
            }
            PluginSource::Linked
                if !self.root_path.starts_with(store_root)
                    && Url::from_file_path(&self.root_path).ok().as_ref()
                        == Some(&self.source_uri) =>
            {
                Ok(())
            }
            _ => Err(RegistryError::InvalidRecord),
        }
    }

    fn advance_timestamp(&mut self, when: DateTime<Utc>) -> Result<(), RegistryError> {
        if when < self.updated_at {
            return Err(RegistryError::InvalidRecord);
        }
        self.updated_at = when;
        Ok(())
    }
}

pub(super) fn installed_path(store_root: &Path, id: &PluginId) -> PathBuf {
    store_root.join(super::INSTALLED_DIR).join(id.as_str())
}

pub(super) fn validate_absolute_path(path: &Path) -> Result<(), RegistryError> {
    let clean: PathBuf = path.components().collect();
    if !path.is_absolute()
        || path.as_os_str() != clean.as_os_str()
        || path.file_name().is_none()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
        || path
            .to_str()
            .is_none_or(|text| text.len() > MAX_PATH_BYTES || text.chars().any(char::is_control))
    {
        return Err(RegistryError::InvalidRecord);
    }
    Ok(())
}

fn validate_source(source: &Url) -> Result<(), RegistryError> {
    if source.as_str().len() > MAX_SOURCE_BYTES
        || !source.username().is_empty()
        || source.password().is_some()
    {
        return Err(RegistryError::InvalidRecord);
    }
    if source.scheme() == "file" {
        let path = source
            .to_file_path()
            .map_err(|_| RegistryError::InvalidRecord)?;
        validate_absolute_path(&path)
    } else if source.has_host() && !source.cannot_be_a_base() {
        Ok(())
    } else {
        Err(RegistryError::InvalidRecord)
    }
}
