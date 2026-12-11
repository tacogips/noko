//! Embedded trust for the default plugin registry.
//!
//! The official public key has not yet been provisioned by the owner. Until it
//! is installed here, verification of default-registry releases fails closed.
use crate::plugin_release::{CatalogTrust, PublisherKey};

/// Registry identity reserved for the built-in catalog.
pub const OFFICIAL_REGISTRY_ID: &str = "default";
/// Lowest catalog serial accepted for official metadata. Raise only, never lower.
pub const OFFICIAL_MIN_SERIAL: u64 = 0;
/// Plugin identifiers reserved for the built-in catalog.
pub const RESERVED_OFFICIAL_IDS: &[&str] = &[
    "anydoc",
    "gmail",
    "google-analytics",
    "google-calendar",
    "google-document-ocr",
    "google-documents",
    "google-marketing",
    "google-service",
    "instagram",
    "meta-marketing",
    "notion",
    "pdf",
    "resend",
    "s3",
    "thread",
    "tiktok-business",
    "web",
    "webhooky",
    "wrike",
    "x",
    "youtube",
];

const OFFICIAL_PUBLIC_KEYS: &[u8] = include_bytes!("trust_root/official.pub");

/// Construct trust for the default registry from the embedded public keys.
/// An empty or malformed key file yields no trusted keys.
#[must_use]
pub fn official_trust() -> CatalogTrust {
    #[allow(unused_mut)]
    let mut keys: Vec<PublisherKey> = std::str::from_utf8(OFFICIAL_PUBLIC_KEYS)
        .ok()
        .map(|data| {
            data.lines()
                .filter_map(|line| PublisherKey::parse(line).ok())
                .collect()
        })
        .unwrap_or_default();
    // RFC 8032 test vector, only compiled into unit-test builds.
    #[cfg(test)]
    keys.push(
        PublisherKey::parse(
            "ed25519:d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
        )
        .unwrap(),
    );
    CatalogTrust {
        registry_id: OFFICIAL_REGISTRY_ID.into(),
        keys,
        min_serial: OFFICIAL_MIN_SERIAL,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugin_release::{ReleaseError, verify_release};
    use crate::release_sign::{ReleaseMetadata, sign_release_metadata};
    use ring::{digest, signature::Ed25519KeyPair};
    use serde_json::json;

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    #[test]
    fn trust_root_anchor_verifies_and_enforces_persisted_floor() {
        // Public RFC 8032 test vector; this seed is never compiled into production.
        let seed = [
            0x9d, 0x61, 0xb1, 0x9d, 0xef, 0xfd, 0x5a, 0x60, 0xba, 0x84, 0x4a, 0xf4, 0x92, 0xec,
            0x2c, 0xc4, 0x44, 0x49, 0xc5, 0x69, 0x7b, 0x32, 0x69, 0x19, 0x70, 0x3b, 0xac, 0x03,
            0x1c, 0xae, 0x7f, 0x60,
        ];
        let key = Ed25519KeyPair::from_seed_unchecked(&seed).unwrap();
        let manifest = "id = 'gmail'\nversion = '1.0.0'\n";
        let sha = |data: &[u8]| {
            format!(
                "sha256:{}",
                hex(digest::digest(&digest::SHA256, data).as_ref())
            )
        };
        let metadata = ReleaseMetadata {
            registry_id: "default".into(),
            plugin_id: "gmail".into(),
            version: "1.0.0".into(),
            target: "any".into(),
            manifest_sha256: sha(manifest.as_bytes()),
            archive_sha256: sha(b"archive"),
            catalog_serial: 5,
        };
        let mut release = serde_json::to_value(&metadata).unwrap();
        release["manifest"] = json!(manifest);
        release["signatures"] = json!([sign_release_metadata(&metadata, &key).unwrap()]);
        let index = serde_json::to_vec(&json!({"registry":{"id":"default"},"packages":[{"name":"gmail","directory":".","archiveURL":"https://example.test/archive","archiveSHA256":metadata.archive_sha256,"pluginRelease":release}]})).unwrap();
        let mut trust = official_trust();
        assert!(verify_release(&index, "gmail", &trust).is_ok());
        trust.min_serial = 6;
        assert!(matches!(
            verify_release(&index, "gmail", &trust),
            Err(ReleaseError::Rollback)
        ));
    }
}
