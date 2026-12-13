use noko_pkg::{
    plugin_release::{CatalogTrust, PublisherKey, verify_release},
    release_sign::{ReleaseMetadata, sign_release_metadata},
};
use ring::{
    digest,
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use serde_json::json;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn sha(bytes: &[u8]) -> String {
    format!(
        "sha256:{}",
        hex(digest::digest(&digest::SHA256, bytes).as_ref())
    )
}

#[test]
fn release_sign_round_trip_and_tampering() {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let manifest = "id = 'example'\nversion = '1.0.0'\n";
    let metadata = ReleaseMetadata {
        registry_id: "custom".into(),
        plugin_id: "example".into(),
        version: "1.0.0".into(),
        target: "any".into(),
        manifest_sha256: sha(manifest.as_bytes()),
        archive_sha256: sha(b"archive"),
        catalog_serial: 5,
    };
    let signature = sign_release_metadata(&metadata, &key).unwrap();
    let mut release = serde_json::to_value(&metadata).unwrap();
    release["manifest"] = json!(manifest);
    release["signatures"] = json!([signature]);
    let mut index = json!({"registry":{"id":"custom"},"packages":[{"name":"example","directory":".","archiveURL":"https://example.test/archive","archiveSHA256":metadata.archive_sha256,"pluginRelease":release}]});
    let trust = CatalogTrust {
        registry_id: "custom".into(),
        keys: vec![
            PublisherKey::parse(&format!("ed25519:{}", hex(key.public_key().as_ref()))).unwrap(),
        ],
        min_serial: 5,
    };
    assert!(verify_release(&serde_json::to_vec(&index).unwrap(), "example", &trust).is_ok());
    index["packages"][0]["pluginRelease"]["catalogSerial"] = json!(6);
    assert!(verify_release(&serde_json::to_vec(&index).unwrap(), "example", &trust).is_err());
}

#[test]
fn release_sign_official_registry_cannot_be_replaced_by_enrolled_key() {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let manifest = "id = 'example'\nversion = '1.0.0'\n";
    let metadata = ReleaseMetadata {
        registry_id: "default".into(),
        plugin_id: "example".into(),
        version: "1.0.0".into(),
        target: "any".into(),
        manifest_sha256: sha(manifest.as_bytes()),
        archive_sha256: sha(b"archive"),
        catalog_serial: 5,
    };
    let mut release = serde_json::to_value(&metadata).unwrap();
    release["manifest"] = json!(manifest);
    release["signatures"] = json!([sign_release_metadata(&metadata, &key).unwrap()]);
    let index = json!({"registry":{"id":"default"},"packages":[{"name":"example","directory":".","archiveURL":"https://example.test/archive","archiveSHA256":metadata.archive_sha256,"pluginRelease":release}]});
    let trust = CatalogTrust {
        registry_id: "default".into(),
        keys: vec![
            PublisherKey::parse(&format!("ed25519:{}", hex(key.public_key().as_ref()))).unwrap(),
        ],
        min_serial: 0,
    };
    assert!(verify_release(&serde_json::to_vec(&index).unwrap(), "example", &trust).is_err());
}

#[test]
fn release_sign_custom_registry_cannot_shadow_official_ids() {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let manifest = "id = 'gmail'\nversion = '1.0.0'\n";
    let metadata = ReleaseMetadata {
        registry_id: "custom".into(),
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
    let index = json!({"registry":{"id":"custom"},"packages":[{"name":"gmail","directory":".","archiveURL":"https://example.test/archive","archiveSHA256":metadata.archive_sha256,"pluginRelease":release}]});
    let trust = CatalogTrust {
        registry_id: "custom".into(),
        keys: vec![
            PublisherKey::parse(&format!("ed25519:{}", hex(key.public_key().as_ref()))).unwrap(),
        ],
        min_serial: 0,
    };
    assert!(matches!(
        verify_release(&serde_json::to_vec(&index).unwrap(), "gmail", &trust),
        Err(noko_pkg::plugin_release::ReleaseError::RegistryMismatch)
    ));
}
