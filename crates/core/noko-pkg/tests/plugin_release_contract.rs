use noko_pkg::plugin_release::{
    CatalogTrust, PublisherKey, ReleaseError, verify_all, verify_release,
};
use ring::{
    digest,
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use serde_json::{Value, json};

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn sha(bytes: &[u8]) -> String {
    format!(
        "sha256:{}",
        hex(digest::digest(&digest::SHA256, bytes).as_ref())
    )
}
fn fixture() -> (Value, CatalogTrust) {
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let publisher =
        PublisherKey::parse(&format!("ed25519:{}", hex(key.public_key().as_ref()))).unwrap();
    let manifest = "id = 'example'\nversion = '1.0.0'\n";
    let manifest_sha = sha(manifest.as_bytes());
    let archive_sha = sha(b"archive");
    let message = [
        "noko-plugin-release-v1",
        "registry",
        "example",
        "1.0.0",
        "any",
        &manifest_sha,
        &archive_sha,
        "9",
        "",
    ]
    .join("\n");
    let sig = hex(key.sign(message.as_bytes()).as_ref());
    let value = json!({"registry":{"id":"registry"},"packages":[{"name":"example","directory":".","archiveURL":"https://example.test/archive","archiveSHA256":archive_sha,"pluginRelease":{"registryId":"registry","pluginId":"example","version":"1.0.0","target":"any","manifestSHA256":manifest_sha,"archiveSHA256":archive_sha,"catalogSerial":9,"manifest":manifest,"signatures":[{"keyId":publisher.key_id(),"algorithm":"ed25519","signature":sig}]}}]});
    (
        value,
        CatalogTrust {
            registry_id: "registry".into(),
            keys: vec![publisher],
            min_serial: 9,
        },
    )
}
fn verify(
    value: &Value,
    trust: &CatalogTrust,
) -> Result<noko_pkg::plugin_release::VerifiedPluginRelease, ReleaseError> {
    verify_release(&serde_json::to_vec(value).unwrap(), "example", trust)
}
#[test]
fn signed_release_and_rejections() {
    let (value, trust) = fixture();
    let release = verify(&value, &trust).unwrap();
    assert_eq!(release.plugin_id(), "example");
    assert_eq!(release.catalog_serial(), 9);
    assert_eq!(
        verify_all(&serde_json::to_vec(&value).unwrap(), &trust)
            .unwrap()
            .len(),
        1
    );
    let mut no_keys = trust.clone();
    no_keys.keys.clear();
    assert_eq!(
        verify(&value, &no_keys).unwrap_err(),
        ReleaseError::Untrusted
    );
    let mut other = value.clone();
    other["packages"][0]["pluginRelease"]["signatures"] = json!([]);
    assert_eq!(verify(&other, &trust).unwrap_err(), ReleaseError::Untrusted);
    let mut other = value.clone();
    other["packages"][0]["pluginRelease"]["manifest"] = json!("tampered");
    assert_eq!(
        verify(&other, &trust).unwrap_err(),
        ReleaseError::DigestMismatch
    );
    let mut other = value.clone();
    other["packages"][0]["archiveSHA256"] = json!(sha(b"other"));
    assert_eq!(
        verify(&other, &trust).unwrap_err(),
        ReleaseError::ArchiveMismatch
    );
    let mut newer = trust.clone();
    newer.min_serial = 10;
    assert_eq!(verify(&value, &newer).unwrap_err(), ReleaseError::Rollback);
    let mut other = value.clone();
    other["packages"][0]["pluginRelease"]["registryId"] = json!("other");
    assert_eq!(
        verify(&other, &trust).unwrap_err(),
        ReleaseError::RegistryMismatch
    );
    let mut other = value.clone();
    other["registry"]["id"] = json!("other");
    assert_eq!(
        verify(&other, &trust).unwrap_err(),
        ReleaseError::RegistryMismatch
    );
    let mut other = value.clone();
    other["packages"][0]["pluginRelease"]["target"] = json!("foreign-arch");
    assert_eq!(
        verify(&other, &trust).unwrap_err(),
        ReleaseError::PlatformUnsupported
    );
    let mut other = value.clone();
    other["packages"][0]["pluginRelease"]["manifestSHA256"] = json!("0".repeat(64));
    assert_eq!(verify(&other, &trust).unwrap_err(), ReleaseError::Invalid);
    let mut other = value.clone();
    other["packages"]
        .as_array_mut()
        .unwrap()
        .push(json!({"name":"bad","pluginRelease":42}));
    assert_eq!(
        verify_all(&serde_json::to_vec(&other).unwrap(), &trust)
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn cryptographic_failures_are_untrusted() {
    let (value, trust) = fixture();
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
    let key_b = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let publisher_b =
        PublisherKey::parse(&format!("ed25519:{}", hex(key_b.public_key().as_ref()))).unwrap();
    let mut wrong_key = value.clone();
    wrong_key["packages"][0]["pluginRelease"]["signatures"][0]["keyId"] =
        json!(publisher_b.key_id());
    let mut trust_b = trust.clone();
    trust_b.keys = vec![publisher_b];
    assert_eq!(
        verify(&wrong_key, &trust_b).unwrap_err(),
        ReleaseError::Untrusted
    );

    let mut corrupted = value.clone();
    let signature = corrupted["packages"][0]["pluginRelease"]["signatures"][0]["signature"]
        .as_str()
        .unwrap();
    let replacement = if &signature[..2] == "00" { "01" } else { "00" };
    corrupted["packages"][0]["pluginRelease"]["signatures"][0]["signature"] =
        json!(format!("{replacement}{}", &signature[2..]));
    assert_eq!(
        verify(&corrupted, &trust).unwrap_err(),
        ReleaseError::Untrusted
    );

    let mut mutated = value.clone();
    mutated["packages"][0]["pluginRelease"]["version"] = json!("1.0.1");
    assert_eq!(
        verify(&mutated, &trust).unwrap_err(),
        ReleaseError::Untrusted
    );

    let mut uppercase = value.clone();
    let signature = uppercase["packages"][0]["pluginRelease"]["signatures"][0]["signature"]
        .as_str()
        .unwrap()
        .to_ascii_uppercase();
    uppercase["packages"][0]["pluginRelease"]["signatures"][0]["signature"] = json!(signature);
    assert_eq!(
        verify(&uppercase, &trust).unwrap_err(),
        ReleaseError::Untrusted
    );
}

#[test]
fn release_plugin_ids_follow_manifest_policy() {
    let (value, trust) = fixture();
    for id in [
        "apple-test",
        "kaiba-test",
        "monja-test",
        "noko",
        "all",
        "local",
        "-bad",
        "UPPER",
    ] {
        let mut invalid = value.clone();
        invalid["packages"][0]["name"] = json!(id);
        invalid["packages"][0]["pluginRelease"]["pluginId"] = json!(id);
        assert_eq!(
            verify_release(&serde_json::to_vec(&invalid).unwrap(), id, &trust).unwrap_err(),
            ReleaseError::Invalid,
            "{id}"
        );
    }
}
