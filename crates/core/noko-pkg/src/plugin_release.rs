//! Verification of publisher-signed, archive-pinned plugin releases.

use crate::index::{self, ArchiveEntry};
use ring::{digest, signature};
use serde::Deserialize;
use serde_json::Value;

const MANIFEST_LIMIT: usize = 64 * 1024;

/// A publisher's enrolled Ed25519 public key.
#[derive(Debug, Clone)]
pub struct PublisherKey {
    key_id: String,
    bytes: [u8; 32],
}

impl PublisherKey {
    /// Parse the canonical public-key encoding.
    pub fn parse(value: &str) -> Result<Self, ReleaseError> {
        let bytes = decode_hex::<32>(
            value
                .strip_prefix("ed25519:")
                .ok_or(ReleaseError::Invalid)?,
        )?;
        let key_id = hex(digest::digest(&digest::SHA256, &bytes).as_ref());
        Ok(Self { key_id, bytes })
    }

    /// SHA-256 identifier of the public key.
    pub fn key_id(&self) -> &str {
        &self.key_id
    }
}

/// Trusted publisher keys and minimum catalog serial for a registry.
#[derive(Debug, Clone)]
pub struct CatalogTrust {
    pub registry_id: String,
    pub keys: Vec<PublisherKey>,
    pub min_serial: u64,
}

/// A release whose metadata and publisher signature have been verified.
#[derive(Debug, Clone)]
pub struct VerifiedPluginRelease {
    registry_id: String,
    plugin_id: String,
    version: String,
    target: String,
    manifest_sha256: [u8; 32],
    manifest: String,
    archive: ArchiveEntry,
    catalog_serial: u64,
    signature_sha256: [u8; 32],
}

impl VerifiedPluginRelease {
    pub fn registry_id(&self) -> &str {
        &self.registry_id
    }
    pub fn plugin_id(&self) -> &str {
        &self.plugin_id
    }
    pub fn version(&self) -> &str {
        &self.version
    }
    pub fn target(&self) -> &str {
        &self.target
    }
    pub fn manifest_sha256(&self) -> [u8; 32] {
        self.manifest_sha256
    }
    pub fn manifest_toml(&self) -> &str {
        &self.manifest
    }
    pub fn archive(&self) -> &ArchiveEntry {
        &self.archive
    }
    /// SHA-256 digest of the successfully verified signature bytes.
    pub fn signature_sha256(&self) -> [u8; 32] {
        self.signature_sha256
    }
    pub fn catalog_serial(&self) -> u64 {
        self.catalog_serial
    }
}

/// Release metadata verification failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum ReleaseError {
    #[error("invalid release metadata")]
    Invalid,
    #[error("registry identity mismatch")]
    RegistryMismatch,
    #[error("no trusted signature")]
    Untrusted,
    #[error("manifest digest mismatch")]
    DigestMismatch,
    #[error("archive digest mismatch")]
    ArchiveMismatch,
    #[error("catalog serial rollback")]
    Rollback,
    #[error("platform unsupported")]
    PlatformUnsupported,
    #[error("release not found")]
    NotFound,
}

#[derive(Deserialize)]
struct IndexWire {
    registry: RegistryWire,
    packages: Vec<Value>,
}
#[derive(Deserialize)]
struct RegistryWire {
    id: String,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PackageWire {
    name: String,
    plugin_release: Option<ReleaseWire>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReleaseWire {
    registry_id: String,
    plugin_id: String,
    version: String,
    target: String,
    #[serde(rename = "manifestSHA256")]
    manifest_sha256: String,
    #[serde(rename = "archiveSHA256")]
    archive_sha256: String,
    catalog_serial: u64,
    manifest: String,
    signatures: Vec<SignatureWire>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SignatureWire {
    key_id: String,
    algorithm: String,
    signature: String,
}

fn parse_index(index: &[u8], trust: &CatalogTrust) -> Result<IndexWire, ReleaseError> {
    if index.len() as u64 > index::INDEX_LIMIT {
        return Err(ReleaseError::Invalid);
    }
    let wire: IndexWire = serde_json::from_slice(index).map_err(|_| ReleaseError::Invalid)?;
    if wire.packages.len() > index::PACKAGE_LIMIT
        || has_control(&wire.registry.id)
        || has_control(&trust.registry_id)
    {
        return Err(ReleaseError::Invalid);
    }
    if wire.registry.id != trust.registry_id {
        return Err(ReleaseError::RegistryMismatch);
    }
    Ok(wire)
}

/// Verify the named release from a registry index.
pub fn verify_release(
    index: &[u8],
    package: &str,
    trust: &CatalogTrust,
) -> Result<VerifiedPluginRelease, ReleaseError> {
    let wire = parse_index(index, trust)?;
    let mut matches = wire
        .packages
        .iter()
        .filter(|item| item.get("name").and_then(Value::as_str) == Some(package));
    let item = matches.next().ok_or(ReleaseError::NotFound)?;
    if matches.next().is_some() {
        return Err(ReleaseError::Invalid);
    }
    verify_item(item, trust)
}

/// Verify all usable releases, skipping malformed or untrusted entries.
pub fn verify_all(
    index: &[u8],
    trust: &CatalogTrust,
) -> Result<Vec<VerifiedPluginRelease>, ReleaseError> {
    let wire = parse_index(index, trust)?;
    let mut counts = std::collections::HashMap::new();
    for item in &wire.packages {
        if let Some(name) = item.get("name").and_then(Value::as_str) {
            *counts.entry(name).or_insert(0usize) += 1;
        }
    }
    Ok(wire
        .packages
        .iter()
        .filter_map(|item| {
            let name = item.get("name")?.as_str()?;
            if counts.get(name) != Some(&1) {
                return None;
            }
            verify_item(item, trust).ok()
        })
        .collect())
}

fn verify_item(item: &Value, trust: &CatalogTrust) -> Result<VerifiedPluginRelease, ReleaseError> {
    let package: PackageWire =
        serde_json::from_value(item.clone()).map_err(|_| ReleaseError::Invalid)?;
    let release = package.plugin_release.ok_or(ReleaseError::NotFound)?;
    if [
        &package.name,
        &release.registry_id,
        &release.plugin_id,
        &release.version,
        &release.target,
        &release.manifest_sha256,
        &release.archive_sha256,
    ]
    .iter()
    .any(|s| has_control(s))
        || release.signatures.iter().any(|s| {
            [&s.key_id, &s.algorithm, &s.signature]
                .iter()
                .any(|v| has_control(v))
        })
        || item
            .get("archiveURL")
            .and_then(Value::as_str)
            .is_some_and(has_control)
        || item
            .get("archiveSHA256")
            .and_then(Value::as_str)
            .is_some_and(has_control)
        || release.manifest.len() > MANIFEST_LIMIT
        || !crate::plugin_manifest::valid_plugin_id(&release.plugin_id)
        || package.name != release.plugin_id
        || release.version.is_empty()
        || release.version.len() > 64
    {
        return Err(ReleaseError::Invalid);
    }
    if release.registry_id != trust.registry_id {
        return Err(ReleaseError::RegistryMismatch);
    }
    if release.registry_id != crate::trust_root::OFFICIAL_REGISTRY_ID
        && crate::trust_root::RESERVED_OFFICIAL_IDS.contains(&release.plugin_id.as_str())
    {
        return Err(ReleaseError::RegistryMismatch);
    }
    if release.target != "any"
        && release.target != format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
    {
        return Err(ReleaseError::PlatformUnsupported);
    }
    let manifest_sha256 = parse_digest(&release.manifest_sha256)?;
    parse_digest(&release.archive_sha256)?;
    if digest::digest(&digest::SHA256, release.manifest.as_bytes()).as_ref() != manifest_sha256 {
        return Err(ReleaseError::DigestMismatch);
    }
    // Decode the matching package using the existing archive normalizer.
    let subset = serde_json::to_vec(&serde_json::json!({"packages": [item]}))
        .map_err(|_| ReleaseError::Invalid)?;
    let archive = index::read_subset(&subset)
        .map_err(|_| ReleaseError::Invalid)?
        .archive_entry(&package.name)
        .map_err(|_| ReleaseError::Invalid)?
        .ok_or(ReleaseError::Invalid)?;
    if release.archive_sha256 != archive.archive_sha256 {
        return Err(ReleaseError::ArchiveMismatch);
    }
    if release.catalog_serial
        < trust.min_serial.max(
            if trust.registry_id == crate::trust_root::OFFICIAL_REGISTRY_ID {
                crate::trust_root::OFFICIAL_MIN_SERIAL
            } else {
                0
            },
        )
    {
        return Err(ReleaseError::Rollback);
    }
    let message = crate::release_sign::ReleaseMetadata {
        registry_id: release.registry_id.clone(),
        plugin_id: release.plugin_id.clone(),
        version: release.version.clone(),
        target: release.target.clone(),
        manifest_sha256: release.manifest_sha256.clone(),
        archive_sha256: release.archive_sha256.clone(),
        catalog_serial: release.catalog_serial,
    }
    .canonical_bytes()?;
    // An operator-supplied CatalogTrust must never replace the official anchor.
    let official;
    let trust = if trust.registry_id == crate::trust_root::OFFICIAL_REGISTRY_ID {
        official = crate::trust_root::official_trust();
        &official
    } else {
        trust
    };
    let verified_signature = release
        .signatures
        .iter()
        .find_map(|sig| {
            if sig.algorithm != "ed25519" {
                return None;
            }
            let Ok(bytes) = decode_hex::<64>(&sig.signature) else {
                return None;
            };
            trust
                .keys
                .iter()
                .any(|key| {
                    key.key_id == sig.key_id
                        && signature::UnparsedPublicKey::new(&signature::ED25519, key.bytes)
                            .verify(&message, &bytes)
                            .is_ok()
                })
                .then_some(bytes)
        })
        .ok_or(ReleaseError::Untrusted)?;
    let mut signature_sha256 = [0; 32];
    signature_sha256.copy_from_slice(digest::digest(&digest::SHA256, &verified_signature).as_ref());
    Ok(VerifiedPluginRelease {
        registry_id: release.registry_id,
        plugin_id: release.plugin_id,
        version: release.version,
        target: release.target,
        manifest_sha256,
        manifest: release.manifest,
        archive,
        catalog_serial: release.catalog_serial,
        signature_sha256,
    })
}

fn has_control(s: &str) -> bool {
    s.chars().any(char::is_control)
}
fn parse_digest(s: &str) -> Result<[u8; 32], ReleaseError> {
    decode_hex(s.strip_prefix("sha256:").ok_or(ReleaseError::Invalid)?)
}
fn decode_hex<const N: usize>(s: &str) -> Result<[u8; N], ReleaseError> {
    if s.len() != N * 2
        || !s
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(ReleaseError::Invalid);
    }
    let mut bytes = [0; N];
    for (i, pair) in s.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let nibble = |b: u8| {
            if b.is_ascii_digit() {
                b - b'0'
            } else {
                b - b'a' + 10
            }
        };
        bytes[i] = nibble(pair[0]) * 16 + nibble(pair[1]);
    }
    Ok(bytes)
}
fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        let _ = write!(out, "{b:02x}");
    }
    out
}
