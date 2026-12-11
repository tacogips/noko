//! Installed dependencies under the install lock and user lockfile migration.
#![cfg(unix)]

use noko_pkg::{
    materialize,
    package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig, StoreError},
    skills::SkillScope,
};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
};

fn package(root: &Path, name: &str, dependencies: &[&str]) {
    fs::create_dir_all(root).unwrap();
    fs::write(root.join("workflow.json"), r#"{"id":"example","nodes":[]}"#).unwrap();
    let manifest = |digest: &str| {
        serde_json::to_vec(&json!({
            "name": name, "version": "1.0.0", "kind": "workflow",
            "dependencies": dependencies,
            "integrity": {"algorithm": "sha256",
                "format": noko_pkg::manifest::INTEGRITY_FORMAT, "digest": digest}
        }))
        .unwrap()
    };
    let path = root.join("noko-package.json");
    fs::write(&path, manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap();
    let digest = noko_pkg::integrity::inspect_package(root)
        .unwrap()
        .digest()
        .to_owned();
    fs::write(path, manifest(&digest)).unwrap();
}

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    old: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let fixture = Self {
            home: root.join("home"),
            old: root.join("old"),
            _temp: temp,
        };
        fs::create_dir_all(&fixture.home).unwrap();
        fs::create_dir_all(&fixture.old).unwrap();
        package(&fixture.source("dependency"), "dependency", &[]);
        package(&fixture.source("parent"), "parent", &["dependency"]);
        fixture
    }

    fn source(&self, name: &str) -> PathBuf {
        self.home.parent().unwrap().join("sources").join(name)
    }

    fn store<'a>(&'a self, lock_root: &Path) -> PackageStore<'a> {
        PackageStore::new(
            StoreConfig::with_lockfile_root(self.home.join(".noko"), lock_root.to_owned()),
            SkillScope::User {
                home_directory: &self.home,
                codex_home: None,
            },
        )
    }

    fn install(&self, lock_root: &Path, names: &[&str], overwrite: bool) -> Result<(), StoreError> {
        let materialized: Vec<_> = names
            .iter()
            .map(|name| materialize::source(&self.source(name), lock_root, None).unwrap())
            .collect();
        let inputs: Vec<_> = materialized
            .iter()
            .map(|materialized| InstallSource {
                materialized,
                expected_digest: materialized.inspection().digest(),
                branch: None,
            })
            .collect();
        let options = OperationOptions {
            overwrite,
            ..Default::default()
        };
        self.store(lock_root)
            .install(&inputs, options, |_| false)
            .map(|_| ())
    }

    fn anchor(&self) -> PathBuf {
        self.home.join(".noko")
    }

    fn installed(&self, name: &str) -> PathBuf {
        self.anchor()
            .join("packages")
            .join(noko_pkg::index::package_filesystem_key(name))
    }

    fn receipt(&self, name: &str) -> PathBuf {
        self.anchor()
            .join("packages")
            .join(noko_pkg::installed::admission_receipt_path(name).unwrap())
    }
}

fn read(path: &Path) -> Value {
    serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
}

#[test]
fn dependency_changed_after_the_early_check_is_refused_under_the_install_lock() {
    let fixture = Fixture::new();
    let anchor = fixture.anchor();
    fs::create_dir(&anchor).unwrap();
    fixture.install(&anchor, &["dependency"], false).unwrap();
    let lock = fs::read(anchor.join("noko-lock.json")).unwrap();
    let installed = fixture.installed("dependency");
    // Only the parent is supplied, as after a caller found the dependency intact.
    let refused = || {
        let error = fixture.install(&anchor, &["parent"], false).unwrap_err();
        assert!(
            matches!(&error, StoreError::DependencyMismatch(name) if name == "dependency"),
            "{error}"
        );
        assert!(error.to_string().contains("--overwrite"), "{error}");
        assert_eq!(fs::read(anchor.join("noko-lock.json")).unwrap(), lock);
        assert!(!fixture.installed("parent").exists());
    };
    fs::write(installed.join("workflow.json"), r#"{"id":"changed"}"#).unwrap();
    refused();
    fs::remove_dir_all(&installed).unwrap();
    refused();
    fixture.install(&anchor, &["dependency"], true).unwrap();
    fixture.install(&anchor, &["parent"], false).unwrap();
}

#[test]
fn migration_is_idempotent_and_completes_an_interrupted_run() {
    let fixture = Fixture::new();
    fixture
        .install(&fixture.old, &["dependency", "parent"], false)
        .unwrap();
    let original = fs::read(fixture.old.join("noko-lock.json")).unwrap();
    let stale = fs::read(fixture.receipt("parent")).unwrap();
    let anchor = fixture.anchor();

    let first = fixture.store(&anchor).migrate_lockfile().unwrap();
    assert_eq!(first.destination, anchor.join("noko-lock.json"));
    assert_eq!(
        first
            .copied
            .iter()
            .map(|entry| (entry.name.as_str(), entry.source.clone()))
            .collect::<Vec<_>>(),
        [
            ("dependency", fixture.old.join("noko-lock.json")),
            ("parent", fixture.old.join("noko-lock.json")),
        ]
    );
    assert!(first.skipped.is_empty(), "{first:?}");
    let migrated = fs::read(anchor.join("noko-lock.json")).unwrap();
    let again = fixture.store(&anchor).migrate_lockfile().unwrap();
    assert_eq!(again, Default::default());

    // The lockfile was published but one receipt was not yet rebound.
    fs::write(fixture.receipt("parent"), &stale).unwrap();
    let resumed = fixture.store(&anchor).migrate_lockfile().unwrap();
    assert_eq!(resumed.copied.len(), 1, "{resumed:?}");
    assert_eq!(resumed.copied[0].name, "parent");
    assert_eq!(fs::read(anchor.join("noko-lock.json")).unwrap(), migrated);
    assert_ne!(fs::read(fixture.receipt("parent")).unwrap(), stale);
    assert_eq!(
        fs::read(fixture.old.join("noko-lock.json")).unwrap(),
        original
    );
    // The migrated references still replay from the new lock root.
    let requests = fixture.store(&anchor).replay_requests(true).unwrap();
    for entry in requests.entries() {
        let reference = entry.source.reference.as_deref().unwrap();
        assert_eq!(
            anchor.join(reference).canonicalize().unwrap(),
            fixture.source(&entry.name)
        );
    }
}

#[test]
fn migration_keeps_anchor_entries_and_drops_unavailable_dependents() {
    let fixture = Fixture::new();
    fixture
        .install(&fixture.old, &["dependency", "parent"], false)
        .unwrap();
    let anchor = fixture.anchor();
    let installed = fixture.installed("dependency").join("workflow.json");
    let intact = fs::read(&installed).unwrap();
    fs::write(&installed, r#"{"id":"changed"}"#).unwrap();
    let report = fixture.store(&anchor).migrate_lockfile().unwrap();
    assert!(report.copied.is_empty(), "{report:?}");
    let reason = |name: &str| {
        report
            .skipped
            .iter()
            .find(|entry| entry.name == name)
            .map(|entry| entry.reason.clone())
            .unwrap()
    };
    assert!(reason("dependency").contains("installed tree"));
    assert!(reason("parent").contains("dependency dependency is not available"));
    assert!(!anchor.join("noko-lock.json").exists());

    fs::write(&installed, intact).unwrap();
    // An entry already in the anchor lockfile is never replaced.
    let mut lock = read(&fixture.old.join("noko-lock.json"));
    lock["packages"].as_object_mut().unwrap().remove("parent");
    lock["packages"]["dependency"]["version"] = "9.0.0".into();
    fs::write(
        anchor.join("noko-lock.json"),
        serde_json::to_vec(&lock).unwrap(),
    )
    .unwrap();
    let report = fixture.store(&anchor).migrate_lockfile().unwrap();
    assert_eq!(report.copied.len(), 1, "{report:?}");
    assert_eq!(report.copied[0].name, "parent");
    assert!(report.skipped[0].reason.contains("different entry"));
    let merged = read(&anchor.join("noko-lock.json"));
    assert_eq!(merged["packages"]["dependency"]["version"], "9.0.0");
    assert_eq!(merged["packages"]["parent"]["version"], "1.0.0");
}
