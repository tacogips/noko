//! Real Riela package shapes: bare digests, namespaced add-ons and shared skills.
#![cfg(unix)]

use noko_pkg::{
    integrity::inspect_package,
    manifest::{ManifestSource, WorkflowManifest},
    materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig, StoreError},
    skills::{SkillError, SkillScope},
};
use noko_registry::IntegrityStatus;
use serde_json::{Value, json};
use std::{fs, path::Path};

// Computed outside the code under test, over
// `path:notes/readme.txt\nhello\n\npath:workflow.json\n{"id":"example","nodes":[]}\n`
// with `shasum -a 256` and `md5`.
const SHA256: &str = "0fa1a0c73705b019b20539b60985056824cb5add9ddc578c75fcfbe27c4d36ef";
const MD5: &str = "ce37fe105e629435c05f6aa58f52d6ea";

fn write(root: &Path, leaf: &str, bytes: &[u8]) {
    let target = root.join(leaf);
    fs::create_dir_all(target.parent().unwrap()).unwrap();
    fs::write(target, bytes).unwrap();
}

fn payload(root: &Path) {
    write(root, "workflow.json", br#"{"id":"example","nodes":[]}"#);
    write(root, "notes/readme.txt", b"hello\n");
    write(root, ".DS_Store", b"ignored");
    write(root, "notes/riela-package.json", b"ignored");
}

fn riela_manifest(sha256: Option<&str>, md5: Option<&str>) -> Value {
    let mut manifest = json!({"name":"fixture","version":"1.0.0","workflow":"workflow.json"});
    if let Some(digest) = sha256 {
        manifest["integrity"] = json!({"digestAlgorithm":"sha256","digest":digest,"signatures":[]});
    }
    if let Some(checksum) = md5 {
        manifest["checksumAlgorithm"] = "md5".into();
        manifest["checksum"] = checksum.into();
    }
    manifest
}

fn matches(root: &Path, manifest: &Value) -> Option<bool> {
    write(
        root,
        "riela-package.json",
        &serde_json::to_vec(manifest).unwrap(),
    );
    inspect_package(root).unwrap().declared_checksum_matches()
}

#[test]
fn bare_riela_digest_matches_and_installs_without_becoming_a_v1_digest() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let source = home.join("source");
    payload(&source);
    let upper = SHA256.to_ascii_uppercase();
    assert_eq!(
        matches(&source, &riela_manifest(Some(&upper), Some(MD5))),
        Some(true)
    );
    let inspection = inspect_package(&source).unwrap();
    let (_, manifest) = inspection.manifests().workflow.as_ref().unwrap();
    let integrity = manifest.integrity.as_ref().unwrap();
    assert_eq!(integrity.format, None);
    assert_eq!(integrity.digest, SHA256);
    assert_ne!(inspection.digest(), format!("sha256:{SHA256}"));
    // The bare value is never an acceptable trusted v1 digest.
    assert_eq!(
        inspection.registry_view(Some(SHA256)).unwrap().integrity,
        IntegrityStatus::Mismatch
    );

    let materialized = materialize::source(&source, &home, None).unwrap();
    let scope = home.join(".noko");
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), scope.clone()),
        SkillScope::User {
            home_directory: &home,
            codex_home: None,
        },
    );
    fs::create_dir(&scope).unwrap();
    let done = store
        .install(
            &[InstallSource {
                materialized: &materialized,
                expected_digest: materialized.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| false,
        )
        .unwrap();
    assert_eq!(
        done.lock.packages["fixture"].trusted_digest().unwrap(),
        inspection.digest()
    );
}

#[test]
fn tampered_payload_fails_each_declared_digest_combination() {
    for (sha256, md5) in [
        (Some(SHA256), None),
        (None, Some(MD5)),
        (Some(SHA256), Some(MD5)),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        payload(&root);
        let manifest = riela_manifest(sha256, md5);
        assert_eq!(matches(&root, &manifest), Some(true));
        write(&root, "notes/readme.txt", b"tampered\n");
        assert_eq!(matches(&root, &manifest), Some(false));
        assert!(materialize::source(&root, &root, None).is_err());
    }
}

#[test]
fn one_wrong_digest_is_not_covered_by_a_right_one() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    payload(&root);
    let wrong_sha256 = "0".repeat(64);
    let wrong_md5 = "0".repeat(32);
    let v1 = format!("sha256:{wrong_sha256}");
    for manifest in [
        riela_manifest(Some(SHA256), Some(&wrong_md5)),
        riela_manifest(Some(&wrong_sha256), Some(MD5)),
        riela_manifest(Some(&v1), Some(MD5)),
    ] {
        assert_eq!(matches(&root, &manifest), Some(false), "{manifest}");
    }
}

fn decode(value: &Value, source: ManifestSource) -> Result<WorkflowManifest, String> {
    WorkflowManifest::decode(&serde_json::to_vec(value).unwrap(), source)
        .map_err(|error| error.to_string())
}

fn noko_manifest(digest: &str) -> Value {
    json!({
        "name":"fixture","version":"1.0.0",
        "integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":digest}
    })
}

#[test]
fn bare_digest_stays_rejected_for_noko_manifests() {
    let v1 = format!("sha256:{SHA256}");
    decode(&noko_manifest(&v1), ManifestSource::Noko).unwrap();
    assert!(decode(&noko_manifest(SHA256), ManifestSource::Noko).is_err());
    let mut unformatted = noko_manifest(SHA256);
    unformatted["integrity"]
        .as_object_mut()
        .unwrap()
        .remove("format");
    assert!(decode(&unformatted, ManifestSource::Noko).is_err());
    // A bare value claiming the v1 format is rejected for Riela too.
    assert!(decode(&noko_manifest(SHA256), ManifestSource::Riela).is_err());
}

fn with_addon(mut manifest: Value, name: &str, version: &str) -> Value {
    manifest["addons"] = json!([{"name":name,"version":version,"sourcePath":"addons/one"}]);
    manifest
}

fn with_pin(mut manifest: Value, name: &str, version: &str) -> Value {
    manifest["dependencies"] =
        json!([{"packageId":"other","addons":[{"name":name,"version":version}]}]);
    manifest
}

#[test]
fn namespaced_addons_and_dependency_pins_are_riela_only() {
    let riela = riela_manifest(None, None);
    let noko = noko_manifest(&format!("sha256:{SHA256}"));
    for name in ["tacogips/youtube-mp4-download", "examples/greeting-shell"] {
        for build in [with_addon, with_pin] {
            decode(&build(riela.clone(), name, "1"), ManifestSource::Riela).unwrap();
            assert!(decode(&build(noko.clone(), name, "1"), ManifestSource::Noko).is_err());
        }
    }
}

#[test]
fn empty_addon_name_or_version_is_rejected() {
    let riela = riela_manifest(None, None);
    for build in [with_addon, with_pin] {
        for (name, version) in [("", "1"), ("  ", "1"), ("examples/shell", "")] {
            assert!(decode(&build(riela.clone(), name, version), ManifestSource::Riela).is_err());
        }
    }
}

#[test]
fn shared_skill_name_requires_overwrite_which_replaces_the_projection() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let scope = home.join(".noko");
    fs::create_dir(&scope).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), scope),
        SkillScope::User {
            home_directory: &home,
            codex_home: None,
        },
    );
    let materialized = ["first", "second"].map(|name| {
        let source = home.join("sources").join(name);
        write(
            &source,
            "workflow.json",
            format!(r#"{{"id":"{name}","nodes":[]}}"#).as_bytes(),
        );
        let mut skills = Vec::new();
        for vendor in ["claude", "codex"] {
            let leaf = format!("skills/{vendor}/riela-workflow");
            write(&source, &format!("{leaf}/SKILL.md"), name.as_bytes());
            skills.push(json!({"vendor":vendor,"name":"riela-workflow","sourcePath":leaf}));
        }
        let manifest = json!({
            "name":name,"version":"1.0.0","workflow":"workflow.json","skills":skills
        });
        write(
            &source,
            "riela-package.json",
            &serde_json::to_vec(&manifest).unwrap(),
        );
        materialize::source(&source, &home, None).unwrap()
    });
    let [first, second] = materialized.each_ref().map(|materialized| InstallSource {
        materialized,
        expected_digest: materialized.inspection().digest(),
        branch: None,
    });
    store
        .install(&[first], OperationOptions::default(), |_| false)
        .unwrap();
    let live = [".claude", ".codex"]
        .map(|vendor| home.join(vendor).join("skills/riela-workflow/SKILL.md"));
    let refused = store
        .install(
            std::slice::from_ref(&second),
            OperationOptions::default(),
            |_| false,
        )
        .unwrap_err();
    assert!(matches!(
        refused,
        StoreError::Skill(SkillError::DestinationExists(_))
    ));
    assert!(
        refused.to_string().contains("pass --overwrite"),
        "{refused}"
    );
    for path in &live {
        assert_eq!(fs::read(path).unwrap(), b"first");
    }
    let overwrite = OperationOptions {
        overwrite: true,
        ..OperationOptions::default()
    };
    store.install(&[second], overwrite, |_| false).unwrap();
    for path in &live {
        assert_eq!(fs::read(path).unwrap(), b"second");
    }
}
