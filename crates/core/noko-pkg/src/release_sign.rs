//! Canonical signing of plugin release metadata.
use ring::{
    digest,
    signature::{Ed25519KeyPair, KeyPair},
};
use serde::{Deserialize, Serialize};

use crate::plugin_release::ReleaseError;

/// Fields bound to the publisher's signature.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseMetadata {
    pub registry_id: String,
    pub plugin_id: String,
    pub version: String,
    pub target: String,
    #[serde(rename = "manifestSHA256")]
    pub manifest_sha256: String,
    #[serde(rename = "archiveSHA256")]
    pub archive_sha256: String,
    pub catalog_serial: u64,
}

/// Signature in the catalog wire format.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SignedMetadata {
    pub key_id: String,
    pub algorithm: String,
    pub signature: String,
}

impl ReleaseMetadata {
    pub(crate) fn canonical_bytes(&self) -> Result<Vec<u8>, ReleaseError> {
        if [
            &self.registry_id,
            &self.plugin_id,
            &self.version,
            &self.target,
            &self.manifest_sha256,
            &self.archive_sha256,
        ]
        .iter()
        .any(|v| v.is_empty() || v.chars().any(char::is_control))
        {
            return Err(ReleaseError::Invalid);
        }
        Ok(format!(
            "noko-plugin-release-v1\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n",
            self.registry_id,
            self.plugin_id,
            self.version,
            self.target,
            self.manifest_sha256,
            self.archive_sha256,
            self.catalog_serial
        )
        .into_bytes())
    }
}

/// Sign metadata using an Ed25519 key pair.
pub fn sign_release_metadata(
    metadata: &ReleaseMetadata,
    signing_key: &Ed25519KeyPair,
) -> Result<SignedMetadata, ReleaseError> {
    let message = metadata.canonical_bytes()?;
    Ok(SignedMetadata {
        key_id: hex(digest::digest(&digest::SHA256, signing_key.public_key().as_ref()).as_ref()),
        algorithm: "ed25519".into(),
        signature: hex(signing_key.sign(&message).as_ref()),
    })
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(out, "{byte:02x}");
    }
    out
}
