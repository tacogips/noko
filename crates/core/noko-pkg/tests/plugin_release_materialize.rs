#![cfg(unix)]

use noko_pkg::{
    archive::{self, ArchiveMethod},
    plugin_catalog::PluginCatalog,
    plugin_release::{CatalogTrust, PublisherKey, verify_release},
};
use ring::{
    digest,
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use serde_json::json;
use std::{fmt::Write as _, fs};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const MANIFEST: &str = "id = 'fixture'\nname = 'Fixture'\nversion = '1.0.0'\n";

fn hex(bytes: &[u8]) -> String {
    let mut result = String::new();
    for byte in bytes {
        write!(result, "{byte:02x}").unwrap();
    }
    result
}
fn sha(bytes: &[u8]) -> String {
    format!(
        "sha256:{}",
        hex(digest::digest(&digest::SHA256, bytes).as_ref())
    )
}

async fn exercise(archive_manifest: &str, release_version: &str, expected_error: Option<&str>) {
    let temporary = tempfile::tempdir().unwrap();
    let base = temporary.path().canonicalize().unwrap();
    let source = base.join("source");
    let staging = base.join("staging");
    fs::create_dir(&source).unwrap();
    fs::create_dir(&staging).unwrap();
    fs::write(source.join("noko-plugin.toml"), archive_manifest).unwrap();
    let archive = base.join("archive.zip");
    archive::pack_package_archive(&source, &archive, ArchiveMethod::Store, None).unwrap();
    let archive_bytes = fs::read(archive).unwrap();
    let archive_digest = sha(&archive_bytes);
    let manifest_digest = sha(MANIFEST.as_bytes());
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/archive.zip"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(archive_bytes))
        .mount(&server)
        .await;
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let public_key = key.public_key().as_ref();
    let key_id = hex(digest::digest(&digest::SHA256, public_key).as_ref());
    let signing_message = format!(
        "noko-plugin-release-v1\nmain\nfixture\n{release_version}\nany\n{manifest_digest}\n{archive_digest}\n1\n"
    );
    let signature = hex(key.sign(signing_message.as_bytes()).as_ref());
    let index = serde_json::to_vec(&json!({
        "registry": {"id": "main"},
        "packages": [{"name": "fixture", "directory": "packages/fixture",
            "archiveURL": "https://example.test/archive.zip", "archiveSHA256": archive_digest,
            "pluginRelease": {"registryId": "main", "pluginId": "fixture", "version": release_version,
                "target": "any", "manifestSHA256": manifest_digest, "archiveSHA256": archive_digest,
                "catalogSerial": 1, "manifest": MANIFEST,
                "signatures": [{"keyId": key_id, "algorithm": "ed25519", "signature": signature}]}}]
    }))
    .unwrap();
    let trust = CatalogTrust {
        registry_id: "main".into(),
        keys: vec![PublisherKey::parse(&format!("ed25519:{}", hex(public_key))).unwrap()],
        min_serial: 0,
    };
    let release = verify_release(&index, "fixture", &trust).unwrap();
    let catalog = PluginCatalog::new(&server.uri()).unwrap();
    let result = catalog
        .materialize_release(&index, &release, &staging, &CancellationToken::new())
        .await;
    if let Some(expected_error) = expected_error {
        assert_eq!(result.unwrap_err(), expected_error);
    } else {
        let materialized = result.unwrap();
        assert_eq!(
            fs::read(materialized.root().join("noko-plugin.toml")).unwrap(),
            MANIFEST.as_bytes()
        );
        drop(materialized);
    }
    assert_eq!(fs::read_dir(&staging).unwrap().count(), 0);
}

#[tokio::test]
async fn signed_release_materializes_and_cleans_up() {
    exercise(MANIFEST, "1.0.0", None).await;
}

#[tokio::test]
async fn differing_manifest_is_rejected_and_stage_removed() {
    exercise(
        "id = 'fixture'\nname = 'Different'\nversion = '1.0.0'\n",
        "1.0.0",
        Some("plugin manifest digest mismatch"),
    )
    .await;
}

#[tokio::test]
async fn differing_identity_is_rejected_and_stage_removed() {
    exercise(MANIFEST, "1.0.1", Some("plugin manifest identity mismatch")).await;
}
