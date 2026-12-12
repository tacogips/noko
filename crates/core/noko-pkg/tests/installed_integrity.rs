#![cfg(unix)]

use noko_fsafe::Root;
use noko_pkg::{
    index::package_filesystem_key,
    installed::{InstalledError, InstalledReader},
    integrity::inspect_package,
    manifest::INTEGRITY_FORMAT,
    store_lock::StoreGuard,
};
use noko_registry::{
    IntegrityStatus,
    catalog::{
        Catalog, CatalogError, CatalogScope, PackageReader, PluginScope, ResolveError,
        WorkflowQuery, WorkflowScope, resolve_plugin,
    },
    mutable::MutableRegistry,
};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::mpsc,
    time::Duration,
};

const WORKFLOW: &[u8] = br#"{"id":"example","nodes":[]}"#;
const PLUGIN: &str = r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/example"]
host_scopes = ["read"]
"#;

struct Fixture {
    _temp: tempfile::TempDir,
    packages: PathBuf,
    lock_root: PathBuf,
    package: PathBuf,
    digest: String,
    reader: InstalledReader,
}

impl Fixture {
    fn new(plugin: bool) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let packages = base.join("packages");
        let lock_root = base.join("scope");
        let package = packages.join("fixture");
        fs::create_dir_all(&package).unwrap();
        fs::create_dir_all(&lock_root).unwrap();
        fs::write(packages.join(".packages.lock"), b"").unwrap();
        if plugin {
            fs::create_dir(package.join("bin")).unwrap();
            fs::write(package.join("bin/run"), b"#!/bin/sh\nexit 0\n").unwrap();
            fs::set_permissions(package.join("bin/run"), fs::Permissions::from_mode(0o755))
                .unwrap();
            fs::write(package.join("noko-plugin.toml"), PLUGIN).unwrap();
        } else {
            fs::create_dir_all(package.join("flows/example")).unwrap();
            fs::write(package.join("flows/example/workflow.json"), WORKFLOW).unwrap();
            Self::manifest(&package, &format!("sha256:{}", "0".repeat(64)));
        }
        let digest = inspect_package(&package).unwrap().digest().to_owned();
        if !plugin {
            Self::manifest(&package, &digest);
        }
        let reader = InstalledReader::new(packages.clone(), lock_root.clone());
        let fixture = Self {
            _temp: temp,
            packages,
            lock_root,
            package,
            digest,
            reader,
        };
        fixture.pin(&fixture.digest, plugin);
        fixture
    }

    fn manifest(package: &Path, digest: &str) {
        fs::write(
            package.join("noko-package.json"),
            serde_json::to_vec(&json!({
                "name": "fixture", "version": "1.0.0", "workflowDirectory": "flows",
                "workflows": ["example"],
                "integrity": {"algorithm": "sha256", "format": INTEGRITY_FORMAT, "digest": digest}
            }))
            .unwrap(),
        )
        .unwrap();
    }

    fn pin(&self, digest: &str, plugin: bool) {
        fs::write(self.lock_root.join("noko-lock.json"), serde_json::to_vec(&json!({
            "lockfileVersion": 1, "generatedBy": "noko", "packages": {"fixture": {
                "name": "fixture", "version": "1.0.0", "kind": if plugin { "plugin" } else { "workflow" },
                "integrity": {"algorithm": "sha256", "format": INTEGRITY_FORMAT, "digest": digest},
                "source": {"kind": "installed"}
            }}
        })).unwrap()).unwrap();
    }
}

#[test]
fn installed_integrity_workflow_resolution() {
    let high = Fixture::new(false);
    let low = Fixture::new(false);
    high.pin(&format!("sha256:{}", "a".repeat(64)), false);
    let project = high
        .reader
        .inspect("fixture", CatalogScope::Project)
        .unwrap();
    let user = low.reader.inspect("fixture", CatalogScope::User).unwrap();
    assert_eq!(project.manifest.integrity, IntegrityStatus::Mismatch);
    assert_eq!(user.manifest.integrity, IntegrityStatus::Verified);
    let home = high.lock_root.join("home");
    let registry = MutableRegistry::new(home.join("temporary-workflows"), home.join("tmp"));
    let catalog =
        Catalog::new(high.lock_root.clone(), home, registry).with_packages(vec![user, project]);
    let query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "fixture".into(),
        origin_id: None,
        include_deactivated: false,
    };
    assert!(matches!(
        catalog.resolve(&query),
        Err(CatalogError::Resolve(ResolveError::DigestMismatch))
    ));
    high.pin(&high.digest, false);
    let good = high
        .reader
        .inspect("fixture", CatalogScope::Project)
        .unwrap();
    let home = high.lock_root.join("home");
    let registry = MutableRegistry::new(home.join("temporary-workflows"), home.join("tmp"));
    let catalog = Catalog::new(high.lock_root.clone(), home, registry).with_packages(vec![good]);
    assert_eq!(catalog.resolve(&query).unwrap().workflow_id, "example");
}

#[test]
fn installed_integrity_plugin_resolution() {
    let high = Fixture::new(true);
    let low = Fixture::new(true);
    let different = PLUGIN.replace("name = \"Fixture\"", "name = \"Project Fixture\"");
    fs::write(high.package.join("noko-plugin.toml"), different.as_bytes()).unwrap();
    let current_digest = inspect_package(&high.package).unwrap().digest().to_owned();
    assert_ne!(high.digest, current_digest);
    high.pin(&high.digest, true);
    let project = high
        .reader
        .inspect_plugin("fixture", PluginScope::Project, true)
        .unwrap();
    let user = low
        .reader
        .inspect_plugin("fixture", PluginScope::User, true)
        .unwrap();
    assert_eq!(project.integrity, IntegrityStatus::Mismatch);
    assert_eq!(user.integrity, IntegrityStatus::Verified);
    let manifest_digest = ring::digest::digest(&ring::digest::SHA256, different.as_bytes());
    assert_eq!(project.manifest_digest, manifest_digest.as_ref());
    assert_ne!(project.manifest_digest, user.manifest_digest);
    assert_eq!(project.actions[0].pinned_executable, Path::new("bin/run"));
    assert!(matches!(
        resolve_plugin("noko/example", &[], &[user.clone(), project]),
        Err(ResolveError::DigestMismatch)
    ));

    high.pin(&current_digest, true);
    let project = high
        .reader
        .inspect_plugin("fixture", PluginScope::Project, true)
        .unwrap();
    assert_eq!(project.integrity, IntegrityStatus::Verified);
    let entries = [user, project];
    let winner = resolve_plugin("noko/example", &["read".into()], &entries).unwrap();
    assert_eq!(winner.manifest_digest, manifest_digest.as_ref());
    assert_eq!(winner.effective_scopes, ["read"]);
}

#[test]
fn pending_journal_denies_before_reading_lockfile() {
    let fixture = Fixture::new(false);
    fs::write(fixture.lock_root.join("noko-lock.json"), b"not json").unwrap();
    fs::write(fixture.packages.join(".pkg-txn.json"), b"pending").unwrap();
    let error = fixture
        .reader
        .inspect("fixture", CatalogScope::Project)
        .unwrap_err();
    assert!(matches!(error, InstalledError::PendingPackageTransaction));
}

#[test]
fn shared_guard_lock_digest_matches_selected_bytes_and_fences_writer() {
    use std::fmt::Write;
    let fixture = Fixture::new(false);
    let bytes = fs::read(fixture.lock_root.join("noko-lock.json")).unwrap();
    let mut expected = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref() {
        write!(expected, "{byte:02x}").unwrap();
    }
    let (started_tx, started_rx) = mpsc::channel();
    let (done_tx, done_rx) = mpsc::channel();
    let mut writer = None;
    fixture
        .reader
        .with_shared_guard_and_lock_digest(|guard, digest| {
            assert_eq!(digest, Some(expected.as_str()));
            assert!(guard.require_exclusive().is_err());
            let other = Root::open(&fixture.packages, true, None).unwrap();
            drop(StoreGuard::try_shared(other).unwrap());
            let path = fixture.packages.clone();
            writer = Some(std::thread::spawn(move || {
                started_tx.send(()).unwrap();
                let _guard = StoreGuard::exclusive(Root::open(&path, true, None).unwrap()).unwrap();
                done_tx.send(()).unwrap();
            }));
            started_rx.recv().unwrap();
            assert!(done_rx.recv_timeout(Duration::from_millis(100)).is_err());
            Ok(())
        })
        .unwrap();
    done_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    writer.unwrap().join().unwrap();
}

#[test]
fn shared_guard_lock_digest_handles_absence_and_rejects_pending_journal() {
    let fixture = Fixture::new(false);
    fs::remove_file(fixture.lock_root.join("noko-lock.json")).unwrap();
    fixture
        .reader
        .with_shared_guard_and_lock_digest(|_, digest| {
            assert_eq!(digest, None);
            Ok(())
        })
        .unwrap();
    fs::write(fixture.packages.join(".pkg-txn.json"), b"pending").unwrap();
    assert!(matches!(
        fixture
            .reader
            .with_shared_guard_and_lock_digest::<()>(|_, _| panic!("callback must not run")),
        Err(InstalledError::PendingPackageTransaction)
    ));
}

#[test]
fn shared_guard_lock_digest_rejects_callback_mutations() {
    let fixture = Fixture::new(false);
    let lock = fixture.lock_root.join("noko-lock.json");
    let result = fixture.reader.with_shared_guard_and_lock_digest(|_, _| {
        let mut bytes = fs::read(&lock).unwrap();
        bytes.push(b'\n');
        fs::write(&lock, bytes).unwrap();
        Ok(())
    });
    assert!(matches!(result, Err(InstalledError::DigestMismatch)));
    let result = fixture.reader.with_shared_guard_and_lock_digest(|_, _| {
        fs::write(fixture.packages.join(".pkg-txn.json"), b"pending").unwrap();
        Ok(())
    });
    assert!(matches!(
        result,
        Err(InstalledError::PendingPackageTransaction)
    ));
}

#[test]
fn callback_holds_same_shared_guard_until_return() {
    let fixture = Fixture::new(false);
    let package = fixture
        .reader
        .inspect("fixture", CatalogScope::Project)
        .unwrap();
    let (started_tx, started_rx) = mpsc::channel();
    let (done_tx, done_rx) = mpsc::channel();
    let path = fixture.packages.clone();
    let mut writer = None;
    let mut started_tx = Some(started_tx);
    let mut done_tx = Some(done_tx);
    fixture
        .reader
        .with_verified_installation(&package, "example", &mut |root| {
            assert_eq!(root.stable_path().unwrap(), fixture.package);
            let path = path.clone();
            let started_tx = started_tx.take().unwrap();
            let done_tx = done_tx.take().unwrap();
            writer = Some(std::thread::spawn(move || {
                started_tx.send(()).unwrap();
                let root = Root::open(&path, true, None).unwrap();
                let _guard = StoreGuard::exclusive(root).unwrap();
                done_tx.send(()).unwrap();
            }));
            started_rx.recv().unwrap();
            assert!(done_rx.recv_timeout(Duration::from_millis(100)).is_err());
            Ok(())
        })
        .unwrap();
    done_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    writer.unwrap().join().unwrap();
    assert_eq!(
        fixture.reader.read_verified(&package, "example").unwrap(),
        WORKFLOW
    );
    assert!(fixture.reader.read_verified(&package, "other").is_err());
}

fn catalog_package(fixture: &Fixture) -> noko_registry::catalog::CatalogPackage {
    fixture
        .reader
        .inspect("fixture", CatalogScope::Project)
        .unwrap()
}

fn digest_mismatch(error: Result<(), CatalogError>) {
    assert!(
        matches!(
            error,
            Err(CatalogError::Resolve(ResolveError::DigestMismatch))
        ),
        "{error:?}"
    );
}

#[test]
fn installed_callback_rechecks_package_lock_selection_and_directory_identity() {
    let edited = Fixture::new(false);
    let package = catalog_package(&edited);
    let target = edited.package.join("flows/example/workflow.json");
    digest_mismatch(
        edited
            .reader
            .with_verified_installation(&package, "example", &mut |_| {
                fs::write(
                    &target,
                    br#"{"id":"example","nodes":[],"description":"changed"}"#,
                )
                .unwrap();
                Ok(())
            }),
    );

    let rewritten_lock = Fixture::new(false);
    let package = catalog_package(&rewritten_lock);
    let lock = rewritten_lock.lock_root.join("noko-lock.json");
    let mut bytes = fs::read(&lock).unwrap();
    bytes.push(b'\n'); // Same decoded entry, different selected bytes.
    digest_mismatch(rewritten_lock.reader.with_verified_installation(
        &package,
        "example",
        &mut |_| {
            fs::write(&lock, &bytes).unwrap();
            Ok(())
        },
    ));
    assert_eq!(
        rewritten_lock
            .reader
            .read_verified(&package, "example")
            .unwrap(),
        WORKFLOW
    );

    let replaced_lock = Fixture::new(false);
    let package = catalog_package(&replaced_lock);
    let lock = replaced_lock.lock_root.join("noko-lock.json");
    let replacement = replaced_lock.lock_root.join("replacement");
    fs::copy(&lock, &replacement).unwrap();
    digest_mismatch(replaced_lock.reader.with_verified_installation(
        &package,
        "example",
        &mut |_| {
            fs::rename(&replacement, &lock).unwrap(); // Same bytes, different inode.
            Ok(())
        },
    ));

    let replaced_tree = Fixture::new(false);
    let package = catalog_package(&replaced_tree);
    let staged = replaced_tree.packages.join("replacement");
    fs::create_dir_all(staged.join("flows/example")).unwrap();
    fs::write(staged.join("flows/example/workflow.json"), WORKFLOW).unwrap();
    Fixture::manifest(&staged, &replaced_tree.digest);
    assert_eq!(
        inspect_package(&staged).unwrap().digest(),
        replaced_tree.digest
    );
    digest_mismatch(replaced_tree.reader.with_verified_installation(
        &package,
        "example",
        &mut |_| {
            fs::rename(&replaced_tree.package, replaced_tree.packages.join("old")).unwrap();
            fs::rename(&staged, &replaced_tree.package).unwrap();
            Ok(())
        },
    ));
}

#[test]
fn installed_definition_reader_rejects_stale_bytes_and_callback_aba() {
    let fixture = Fixture::new(false);
    let package = catalog_package(&fixture);
    let relative = "flows/example/workflow.json";
    let file = fixture.package.join(relative);
    let different = br#"{"id":"example","nodes":[],"description":"different definition"}"#;
    assert_eq!(
        fixture.reader.read_verified(&package, "example").unwrap(),
        WORKFLOW
    );
    digest_mismatch(
        fixture
            .reader
            .with_verified_installation(&package, "example", &mut |root| {
                fs::write(&file, different).unwrap();
                assert_eq!(root.read_file(relative, 1024).unwrap(), different);
                fs::write(&file, WORKFLOW).unwrap();
                assert_eq!(
                    inspect_package(&fixture.package).unwrap().digest(),
                    fixture.digest
                );
                Ok(())
            }),
    );
    assert_eq!(
        fixture.reader.read_verified(&package, "example").unwrap(),
        WORKFLOW
    );

    fs::write(&file, different).unwrap();
    assert!(matches!(
        fixture.reader.read_verified(&package, "example"),
        Err(CatalogError::Resolve(ResolveError::DigestMismatch))
    ));
}

#[test]
fn installed_scope_names_use_the_shared_filesystem_key() {
    let fixture = Fixture::new(false);
    let name = "@group/fixture";
    let install = fixture.packages.join(package_filesystem_key(name));
    fs::rename(&fixture.package, &install).unwrap();
    let file = install.join("noko-package.json");
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
    manifest["name"] = name.into();
    fs::write(&file, serde_json::to_vec(&manifest).unwrap()).unwrap();
    let digest = inspect_package(&install).unwrap().digest().to_owned();
    manifest["integrity"]["digest"] = digest.clone().into();
    fs::write(&file, serde_json::to_vec(&manifest).unwrap()).unwrap();
    let lock_file = fixture.lock_root.join("noko-lock.json");
    let mut lock: serde_json::Value =
        serde_json::from_slice(&fs::read(&lock_file).unwrap()).unwrap();
    let mut entry = lock["packages"]
        .as_object_mut()
        .unwrap()
        .remove("fixture")
        .unwrap();
    entry["name"] = name.into();
    entry["integrity"]["digest"] = digest.into();
    lock["packages"][name] = entry;
    fs::write(&lock_file, serde_json::to_vec(&lock).unwrap()).unwrap();

    let candidate = fixture.reader.inspect(name, CatalogScope::Project).unwrap();
    assert_eq!(candidate.root, install);
    assert_eq!(candidate.manifest.name, name);
    assert_eq!(
        fixture.reader.read_verified(&candidate, "example").unwrap(),
        WORKFLOW
    );
}

#[test]
fn installed_plugin_visitor_distinguishes_absence_mismatch_and_drift() {
    let fixture = Fixture::new(true);
    let absent = fixture
        .reader
        .with_plugin_package::<(), InstalledError>("other", |_, _, _| panic!("absent"));
    assert!(matches!(absent, Ok(None)));
    fs::create_dir(fixture.packages.join("other")).unwrap();
    assert!(matches!(
        fixture
            .reader
            .with_plugin_package::<(), InstalledError>("other", |_, _, _| panic!("orphan")),
        Err(InstalledError::InvalidTrust)
    ));
    let exact = fixture
        .reader
        .with_plugin_package::<_, InstalledError>("fixture", |root, entry, inspection| {
            assert_eq!(entry.trusted_digest().unwrap(), inspection.digest());
            assert_eq!(root.stable_path().unwrap(), fixture.package);
            Ok(inspection.digest().to_owned())
        })
        .unwrap();
    assert_eq!(exact.as_deref(), Some(fixture.digest.as_str()));
    assert!(matches!(
        fixture
            .reader
            .with_plugin_package::<(), InstalledError>("fixture", |_, _, _| {
                fs::write(fixture.package.join("bin/run"), b"changed inert bytes").unwrap();
                Ok(())
            }),
        Err(InstalledError::DigestMismatch)
    ));
    assert!(matches!(
        fixture
            .reader
            .with_plugin_package::<(), InstalledError>("fixture", |_, _, _| panic!("mismatch")),
        Err(InstalledError::DigestMismatch)
    ));
}

#[test]
fn installed_callback_rejects_restored_auxiliary_file_changes() {
    let mut fixture = Fixture::new(false);
    let relative = "flows/example/asset.txt";
    let asset = fixture.package.join(relative);
    fs::write(&asset, b"trusted fixture bytes").unwrap();
    fixture.digest = inspect_package(&fixture.package)
        .unwrap()
        .digest()
        .to_owned();
    Fixture::manifest(&fixture.package, &fixture.digest);
    fixture.pin(&fixture.digest, false);
    let package = catalog_package(&fixture);
    digest_mismatch(
        fixture
            .reader
            .with_verified_installation(&package, "example", &mut |root| {
                fs::write(&asset, b"untrusted fixture bytes").unwrap();
                assert_eq!(
                    root.read_file(relative, 1024).unwrap(),
                    b"untrusted fixture bytes"
                );
                fs::write(&asset, b"trusted fixture bytes").unwrap();
                assert_eq!(
                    inspect_package(&fixture.package).unwrap().digest(),
                    fixture.digest
                );
                Ok(())
            }),
    );
    assert_eq!(
        fixture.reader.read_verified(&package, "example").unwrap(),
        WORKFLOW
    );
}

fn capture_receipt(fixture: &Fixture) -> noko_pkg::installed::AdmissionReceiptPublication {
    const STAGE: &str = ".noko-pkg-stage-00000000-0000-4000-8000-000000000001";
    let store = Root::open(&fixture.packages, true, None).unwrap();
    let guard = StoreGuard::exclusive(store).unwrap();
    guard.root().mkdir_at(STAGE, 0o700).unwrap();
    guard
        .root()
        .copy_tree("fixture", guard.root(), &format!("{STAGE}/fixture"))
        .unwrap();
    let staged = guard.root().open_dir(&format!("{STAGE}/fixture")).unwrap();
    let lock = Root::open(&fixture.lock_root, true, None).unwrap();
    let bytes = lock.read_file("noko-lock.json", 1024 * 1024).unwrap();
    let entry = noko_pkg::lockfile::LockFile::decode(&bytes)
        .unwrap()
        .packages
        .remove("fixture")
        .unwrap();
    let publication =
        noko_pkg::installed::capture_admission_receipt(&guard, &lock, &staged, &entry).unwrap();
    assert_eq!(
        publication.store_relative_path,
        noko_pkg::installed::admission_receipt_path("fixture").unwrap()
    );
    assert!(
        !fixture
            .packages
            .join(&publication.store_relative_path)
            .exists()
    );
    assert_eq!(
        lock.read_file("noko-lock.json", 1024 * 1024).unwrap(),
        bytes
    );
    guard.root().remove_sealed_tree(STAGE).unwrap();
    guard.root().mkdir_at(".pkg-admissions", 0o700).unwrap();
    // Stand in for the forthcoming transaction publication. Capture itself
    // never mutates the receipt namespace or portable lockfile.
    guard
        .root()
        .write_atomic(&publication.store_relative_path, &publication.bytes, 0o600)
        .unwrap();
    publication
}

#[test]
fn installed_receipt_preserves_descriptor_spelling_for_a_fresh_catalog_after_disappearance() {
    use noko_registry::{
        catalog::{CatalogSource, DirectSource},
        compact::{CompactStorageError, SpecialistCatalog},
    };
    use std::sync::Arc;

    let mut fixture = Fixture::new(false);
    let observed = fixture.package.join("flows/Observed");
    fs::rename(fixture.package.join("flows/example"), &observed).unwrap();
    let requested = if fixture.package.join("flows/observed").exists() {
        "observed"
    } else {
        "Observed"
    };
    let file = fixture.package.join("noko-package.json");
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
    manifest["workflows"][0] = requested.into();
    fs::write(&file, serde_json::to_vec(&manifest).unwrap()).unwrap();
    fixture.digest = inspect_package(&fixture.package)
        .unwrap()
        .digest()
        .to_owned();
    manifest["integrity"]["digest"] = fixture.digest.clone().into();
    fs::write(&file, serde_json::to_vec(&manifest).unwrap()).unwrap();
    fixture.pin(&fixture.digest, false);

    let original = catalog_package(&fixture);
    let workflow = &original.manifest.workflows[0];
    assert_eq!(workflow.path, Path::new("flows/Observed"));
    assert_eq!(
        fixture
            .reader
            .canonical_workflow_locator(&original, workflow)
            .unwrap(),
        None
    );
    capture_receipt(&fixture);
    assert_eq!(
        fixture
            .reader
            .canonical_workflow_locator(&original, workflow)
            .unwrap(),
        Some(observed.clone())
    );

    let direct = fixture.lock_root.join("shadow");
    let unrelated = fixture.lock_root.join(".noko/workflows/healthy");
    fs::create_dir_all(&unrelated).unwrap();
    fs::create_dir(&direct).unwrap();
    fs::write(direct.join("workflow.json"), WORKFLOW).unwrap();
    fs::write(
        unrelated.join("workflow.json"),
        br#"{"id":"healthy","nodes":[]}"#,
    )
    .unwrap();
    let home = fixture.lock_root.join("home");
    let configure = |installed| {
        Catalog::new(
            fixture.lock_root.clone(),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), home.join("tmp")),
        )
        .with_packages(vec![installed])
        .with_direct_sources(vec![DirectSource {
            scope: CatalogScope::User,
            name: "shadow".into(),
            directory: direct.clone(),
        }])
        .with_package_reader(Arc::new(InstalledReader::new(
            fixture.packages.clone(),
            fixture.lock_root.clone(),
        )))
    };
    let configured = configure(original.clone());
    let origin = configured
        .list()
        .unwrap()
        .into_iter()
        .find(|entry| entry.source == CatalogSource::Package)
        .unwrap()
        .candidate
        .origin_id;
    SpecialistCatalog::refresh(&configured, &fixture.lock_root).unwrap();
    fs::rename(&fixture.package, fixture.packages.join("removed")).unwrap();
    assert!(!observed.exists());

    let unavailable = catalog_package(&fixture);
    assert_eq!(unavailable.manifest.integrity, IntegrityStatus::Mismatch);
    assert_eq!(unavailable.manifest.workflows, original.manifest.workflows);
    let fresh = configure(unavailable.clone());
    assert_eq!(
        fixture
            .reader
            .canonical_workflow_locator(&unavailable, workflow)
            .unwrap(),
        Some(observed)
    );
    for requested_origin in [None, Some(origin.as_str())] {
        assert!(matches!(
            SpecialistCatalog::select(&fresh, &fixture.lock_root, "example", requested_origin),
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::DigestMismatch
            )))
        ));
    }
    assert!(SpecialistCatalog::select(&fresh, &fixture.lock_root, "healthy", None).is_ok());
    assert!(
        fixture
            .reader
            .read_verified(&unavailable, "example")
            .is_err()
    );
}

#[test]
fn installed_receipt_keeps_original_plugin_binding_when_the_live_manifest_is_renamed_or_malformed()
{
    let fixture = Fixture::new(true);
    let low = Fixture::new(true);
    let admitted = fixture
        .reader
        .inspect_plugin("fixture", PluginScope::Project, true)
        .unwrap();
    capture_receipt(&fixture);
    for changed in [
        PLUGIN
            .replace("id = \"fixture\"", "id = \"changed\"")
            .replace("noko/example", "noko/other"),
        "malformed TOML".into(),
    ] {
        fs::write(fixture.package.join("noko-plugin.toml"), changed).unwrap();
        let actual = fixture
            .reader
            .inspect_plugin("fixture", PluginScope::Project, true)
            .unwrap();
        assert_eq!(actual.id, admitted.id);
        assert_eq!(actual.actions, admitted.actions);
        assert_eq!(actual.manifest_digest, admitted.manifest_digest);
        assert_eq!(actual.integrity, IntegrityStatus::Mismatch);
        let shadow = low
            .reader
            .inspect_plugin("fixture", PluginScope::User, true)
            .unwrap();
        assert!(matches!(
            resolve_plugin("noko/example", &[], &[shadow, actual]),
            Err(ResolveError::DigestMismatch)
        ));
    }
}

#[test]
fn installed_receipt_rejects_tampering_wrong_lock_entry_and_nonprivate_modes() {
    let fixture = Fixture::new(false);
    let publication = capture_receipt(&fixture);
    let path = fixture.packages.join(publication.store_relative_path);
    let candidate = catalog_package(&fixture);
    assert!(
        fixture
            .reader
            .canonical_workflow_locator(&candidate, &candidate.manifest.workflows[0])
            .unwrap()
            .is_some()
    );
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        fixture.reader.inspect("fixture", CatalogScope::Project),
        Err(InstalledError::InvalidTrust)
    ));

    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let mut tampered = publication.bytes.clone();
    tampered.push(b'\n');
    fs::write(&path, &tampered).unwrap();
    assert!(
        fixture
            .reader
            .canonical_workflow_locator(&candidate, &candidate.manifest.workflows[0])
            .is_err()
    );

    fs::write(&path, &publication.bytes).unwrap();
    let lock_path = fixture.lock_root.join("noko-lock.json");
    let mut lock: serde_json::Value =
        serde_json::from_slice(&fs::read(&lock_path).unwrap()).unwrap();
    lock["packages"]["fixture"]["source"]["reference"] = "changed provenance".into();
    fs::write(&lock_path, serde_json::to_vec(&lock).unwrap()).unwrap();
    assert!(matches!(
        fixture.reader.inspect("fixture", CatalogScope::Project),
        Err(InstalledError::InvalidTrust)
    ));
}
