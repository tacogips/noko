#![cfg(unix)]

use std::{cell::Cell, fs};

use noko_pkg::package_store::{StoreConfig, StoreError, read_consistent};
use noko_pkg::{
    install_plan::{Candidate, plan_upsert},
    lockfile::LockFile,
    materialize,
    package_store::{
        StageInput, StageMode, StageOptions, prepare_exclusive_pinned, stage_upserts_with_lock_root,
    },
    scanner::{ContainerRequest, Mode},
    skills::SkillScope,
};

fn fixture() -> (tempfile::TempDir, StoreConfig) {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("packages")).unwrap();
    let config = StoreConfig::new(dir.path().canonicalize().unwrap());
    (dir, config)
}

#[test]
fn read_only_does_not_create_a_lock() {
    let (dir, config) = fixture();
    assert!(read_consistent(&config, false, |_, _| unreachable!(), |_, _, _| Ok(())).is_err());
    assert!(!dir.path().join("packages/.packages.lock").exists());
}

#[test]
fn public_install_accepts_a_lockfile_exactly_at_the_size_limit() {
    install_at_lockfile_size(0);
}

#[test]
fn public_install_rejects_a_lockfile_one_byte_over_the_size_limit() {
    install_at_lockfile_size(1);
}

fn install_at_lockfile_size(excess: usize) {
    use noko_pkg::{
        install_plan::PlanError,
        lockfile::{LockEntry, LockSource},
        manifest::{INTEGRITY_FORMAT, ManifestIntegrity, PackageKind},
        package_store::{InstallSource, OperationOptions, PackageStore},
    };
    use std::os::unix::fs::MetadataExt;

    const LIMIT: usize = 16 * 1024 * 1024;
    let (dir, config) = fixture();
    let base = dir.path().canonicalize().unwrap();
    let packages = base.join("packages");
    fs::write(packages.join(".packages.lock"), b"").unwrap();
    let retained = packages.join("retained");
    fs::create_dir(&retained).unwrap();
    let retained_payload = retained.join("payload");
    fs::write(&retained_payload, b"retained payload").unwrap();
    let retained_inode = fs::metadata(&retained).unwrap().ino();
    let source = base.join("source");
    write_plugin(&source, "1.0.0", b"new payload");
    let materialized = materialize::source(&source, &base, None).unwrap();
    let expected_digest = materialized.inspection().digest();
    let install = [InstallSource {
        materialized: &materialized,
        expected_digest,
        branch: None,
    }];
    let mut prior = LockFile::default();
    prior.packages.insert(
        "retained".into(),
        LockEntry {
            name: "retained".into(),
            version: Some(String::new()),
            kind: PackageKind::Plugin,
            registry: None,
            // Removal requires a pinned entry.
            integrity: Some(ManifestIntegrity {
                algorithm: "sha256".into(),
                format: Some(INTEGRITY_FORMAT.into()),
                digest: format!("sha256:{}", "0".repeat(64)),
                signatures: None,
            }),
            source: LockSource {
                kind: "Installed".into(),
                reference: None,
                git_revision: None,
                archive_digest_algorithm: None,
                archive_digest: None,
            },
            dependencies: Vec::new(),
            plugins: Vec::new(),
        },
    );
    let short = plan_upsert(
        &prior,
        &[Candidate {
            registry: None,
            inspection: materialized.inspection(),
            source: materialized.source().clone(),
            expected_digest,
            branch: None,
        }],
    )
    .unwrap();
    let payload = "x".repeat(LIMIT + excess - short.lock_bytes.len());
    prior.packages.get_mut("retained").unwrap().version = Some(payload);
    let bytes = prior.canonical_bytes().unwrap();
    assert!(bytes.len() < LIMIT);
    let mut planned = short.lock;
    planned.packages.insert(
        "retained".into(),
        prior.packages.remove("retained").unwrap(),
    );
    let expected_bytes = planned.canonical_bytes().unwrap();
    assert_eq!(expected_bytes.len(), LIMIT + excess);

    let lock_path = base.join("noko-lock.json");
    fs::write(&lock_path, &bytes).unwrap();
    let old_lock_inode = fs::metadata(&lock_path).unwrap().ino();
    let admin_root = noko_fsafe::Root::open(&base, true, None).unwrap();
    let initial_admin = admin_root.names_at("").unwrap();
    let package_root = noko_fsafe::Root::open(&packages, true, None).unwrap();
    let initial_packages = package_root.inventory().unwrap();
    let store = PackageStore::new(
        config,
        SkillScope::Project {
            working_directory: &base,
        },
    );
    let installed = store.install(&install, OperationOptions::default(), |_| false);
    assert_eq!(fs::metadata(&retained).unwrap().ino(), retained_inode);
    assert_eq!(fs::read(&retained_payload).unwrap(), b"retained payload");
    if excess == 0 {
        assert!(installed.unwrap().lock.packages.contains_key("fixture"));
        assert!(fs::read(&lock_path).unwrap() == expected_bytes);
        assert_eq!(
            fs::read(packages.join("fixture/payload")).unwrap(),
            b"new payload"
        );
        store
            .read(false, |_, _, _, snapshot| {
                assert!(snapshot.selected_bytes.as_deref() == Some(expected_bytes.as_slice()));
                Ok(())
            })
            .unwrap();
    } else {
        assert!(matches!(
            installed,
            Err(StoreError::Plan(PlanError::LockTooLarge))
        ));
        assert_eq!(fs::metadata(&lock_path).unwrap().ino(), old_lock_inode);
        assert!(fs::read(&lock_path).unwrap() == bytes);
        assert_eq!(admin_root.names_at("").unwrap(), initial_admin);
        assert_eq!(package_root.inventory().unwrap(), initial_packages);
        assert!(!packages.join("fixture").exists());
        assert!(store.remove("retained").unwrap().lock.packages.is_empty());
    }
    assert!(!packages.join(".pkg-txn.json").exists());
}

#[test]
fn recovery_holds_the_same_lock_and_then_reads_under_shared() {
    let (dir, config) = fixture();
    let packages = dir.path().join("packages");
    fs::write(packages.join(".packages.lock"), b"lock").unwrap();
    fs::write(packages.join(".pkg-txn.json"), b"pending").unwrap();
    assert!(matches!(
        read_consistent(&config, false, |_, _| unreachable!(), |_, _, _| Ok(())),
        Err(StoreError::PendingPackageTransaction)
    ));
    let recovered_identity = Cell::new(None);
    read_consistent(
        &config,
        true,
        |_, guard| {
            guard.require_exclusive()?;
            recovered_identity.set(Some(guard.lock_identity()));
            guard.root().unlink_at(".pkg-txn.json")?;
            Ok(())
        },
        |_, guard, _| {
            assert!(guard.require_exclusive().is_err());
            assert_eq!(Some(guard.lock_identity()), recovered_identity.get());
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(fs::read(packages.join(".packages.lock")).unwrap(), b"lock");
}

#[test]
fn separate_lock_root_ignores_riela_lock_and_preserves_canonical_bytes() {
    let dir = tempfile::tempdir().unwrap();
    let scope = dir.path().join(".noko");
    fs::create_dir(&scope).unwrap();
    fs::create_dir(scope.join("packages")).unwrap();
    fs::write(scope.join("packages/.packages.lock"), b"").unwrap();
    let config = StoreConfig::with_lockfile_root(
        scope.canonicalize().unwrap(),
        dir.path().canonicalize().unwrap(),
    );
    let ignored = b"{\"lockfileVersion\":1,\"generatedBy\":\"riela\",\"packages\":{}}\n";
    fs::write(dir.path().join("riela-lock.json"), ignored).unwrap();
    read_consistent(
        &config,
        false,
        |_, _| unreachable!(),
        |_, _, snapshot| {
            assert_eq!(snapshot.selected_name, None);
            assert_eq!(snapshot.selected_bytes, None);
            assert_eq!(snapshot.canonical_bytes, None);
            assert!(matches!(
                snapshot.replay_requests(),
                Err(StoreError::InvalidLock)
            ));
            Ok(())
        },
    )
    .unwrap();
    let canonical = b"canonical bytes";
    fs::write(dir.path().join("noko-lock.json"), canonical).unwrap();
    read_consistent(
        &config,
        false,
        |_, _| unreachable!(),
        |_, _, snapshot| {
            assert_eq!(snapshot.selected_name, Some("noko-lock.json"));
            assert_eq!(
                snapshot.selected_bytes.as_deref(),
                Some(canonical.as_slice())
            );
            assert_eq!(
                snapshot.canonical_bytes.as_deref(),
                Some(canonical.as_slice())
            );
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(
        fs::read(dir.path().join("riela-lock.json")).unwrap(),
        ignored
    );
    assert_eq!(
        fs::read(dir.path().join("noko-lock.json")).unwrap(),
        canonical
    );
}

#[test]
fn locked_replay_staging_rejects_drift_and_preserves_live_state() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let scope_path = base.join(".noko");
    fs::create_dir(&scope_path).unwrap();
    fs::create_dir(scope_path.join("packages")).unwrap();
    let config = StoreConfig::with_lockfile_root(scope_path.clone(), base.clone());
    let source = base.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    fs::write(source.join("payload"), b"trusted").unwrap();
    let materialized = materialize::source(&source, &base, None).unwrap();
    let candidates = [Candidate {
        registry: None,
        inspection: materialized.inspection(),
        source: materialized.source().clone(),
        branch: None,
        expected_digest: materialized.inspection().digest(),
    }];
    let lock = plan_upsert(&LockFile::default(), &candidates).unwrap();
    let lock_bytes = format!("  {}\n", String::from_utf8(lock.lock_bytes).unwrap()).into_bytes();
    fs::write(base.join("noko-lock.json"), &lock_bytes).unwrap();
    let live = scope_path.join("packages/fixture");
    fs::create_dir(&live).unwrap();
    fs::write(live.join("old"), b"drifted tree").unwrap();
    let staged_payload = materialized.root().join("payload");
    fs::write(&staged_payload, b"tampered").unwrap();
    let run = || {
        prepare_exclusive_pinned(
            &config,
            |_, _, _| unreachable!(),
            |scope, lock_root, guard, snapshot| {
                let plan = snapshot.plan_ci(&candidates)?;
                assert_eq!(plan.lock_bytes, lock_bytes);
                let sources = [&materialized];
                let input = StageInput {
                    snapshot,
                    plan: &plan,
                    candidates: &candidates,
                    sources: &sources,
                    mode: StageMode::LockedReplay,
                };
                stage_upserts_with_lock_root(
                    scope,
                    lock_root,
                    guard,
                    &input,
                    StageOptions {
                        skill_scope: SkillScope::Project {
                            working_directory: &base,
                        },
                        overwrite: true,
                        scan_mode: Mode::Off,
                        container: ContainerRequest::Off,
                    },
                    |_| false,
                )
            },
        )
    };
    assert!(run().is_err());
    assert_eq!(fs::read(live.join("old")).unwrap(), b"drifted tree");
    assert_eq!(fs::read(base.join("noko-lock.json")).unwrap(), lock_bytes);
    fs::write(&staged_payload, b"trusted").unwrap();
    let batch = run().unwrap();
    assert_eq!(batch.packages.len(), 1);
    assert_eq!(
        batch.packages[0].after_digest,
        materialized.inspection().digest()
    );
    assert_eq!(
        fs::read(
            scope_path
                .join("packages")
                .join(&batch.packages[0].stage_path)
                .join("payload")
        )
        .unwrap(),
        b"trusted"
    );
    assert!(!batch.packages[0].receipt.bytes.is_empty());
    assert_eq!(fs::read(live.join("old")).unwrap(), b"drifted tree");
    assert_eq!(fs::read(base.join("noko-lock.json")).unwrap(), lock_bytes);
}

fn write_plugin(path: &std::path::Path, version: &str, payload: &[u8]) {
    fs::create_dir_all(path).unwrap();
    fs::write(
        path.join("noko-plugin.toml"),
        format!("id = \"fixture\"\nname = \"Fixture\"\nversion = \"{version}\"\n"),
    )
    .unwrap();
    fs::write(path.join("payload"), payload).unwrap();
}

#[test]
fn installed_integrity_locked_replay() {
    use noko_fsafe::Root;
    use noko_pkg::package_store::{OperationOptions, PackageStore};
    use std::os::unix::fs::MetadataExt;

    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let store_path = base.join(".noko");
    let packages = store_path.join("packages");
    fs::create_dir_all(&packages).unwrap();
    fs::write(packages.join(".packages.lock"), b"held persistent lock").unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(store_path, base.clone()),
        SkillScope::Project {
            working_directory: &base,
        },
    );
    let source = base.join("source");
    write_plugin(&source, "1.0.0", b"trusted materialized bytes");
    let trusted = materialize::source(&source, &base, None).unwrap();
    let lock = plan_upsert(
        &LockFile::default(),
        &[Candidate {
            registry: None,
            inspection: trusted.inspection(),
            source: trusted.source().clone(),
            branch: None,
            expected_digest: trusted.inspection().digest(),
        }],
    )
    .unwrap();
    // The replay must preserve exact bytes, not the canonical encoder output.
    let lock_bytes = [b" \n".as_slice(), &lock.lock_bytes, b"\n  "].concat();
    let lock_path = base.join("noko-lock.json");
    fs::write(&lock_path, &lock_bytes).unwrap();
    let lock_inode = fs::metadata(&lock_path).unwrap().ino();
    let requests = store.replay_requests(false).unwrap();
    assert_eq!(requests.entries()[0].name, "fixture");

    let live = packages.join("fixture");
    write_plugin(&live, "1.0.0", b"existing nonmatching bytes");
    write_plugin(&source, "1.0.0", b"existing nonmatching bytes");
    let mismatch = materialize::source(&source, &base, None).unwrap();
    assert_ne!(
        mismatch.inspection().digest(),
        trusted.inspection().digest()
    );
    assert_eq!(mismatch.source(), trusted.source());
    let root = Root::open(&packages, true, None).unwrap();
    let before = root.inventory().unwrap();
    let rejected = store.ci(&requests, &[&mismatch], OperationOptions::default(), |_| {
        false
    });
    assert!(
        matches!(rejected, Err(StoreError::Plan(noko_pkg::install_plan::PlanError::LockMismatch(name))) if name == "fixture")
    );
    assert_eq!(root.inventory().unwrap(), before);
    assert_eq!(
        fs::read(live.join("payload")).unwrap(),
        b"existing nonmatching bytes"
    );
    assert_eq!(fs::read(&lock_path).unwrap(), lock_bytes);
    assert_eq!(fs::metadata(&lock_path).unwrap().ino(), lock_inode);

    write_plugin(&source, "1.0.0", b"trusted materialized bytes");
    let current = materialize::source(&source, &base, Some(&requests.entries()[0])).unwrap();
    let done = store
        .ci(&requests, &[&current], OperationOptions::default(), |_| {
            false
        })
        .unwrap();
    assert_eq!(
        done.changes,
        [noko_pkg::install_plan::Change::Upsert("fixture".into())]
    );
    assert_eq!(
        fs::read(live.join("payload")).unwrap(),
        b"trusted materialized bytes"
    );
    assert_eq!(fs::read(&lock_path).unwrap(), lock_bytes);
    assert_eq!(fs::metadata(&lock_path).unwrap().ino(), lock_inode);
    assert!(packages.join(".pkg-admissions/fixture.json").is_file());
    assert!(!packages.join(".pkg-txn.json").exists());
    assert!(
        root.names_at("")
            .unwrap()
            .iter()
            .all(|entry| !entry.starts_with(".noko-"))
    );
    store
        .read(false, |_, _, guard, snapshot| {
            assert!(guard.require_exclusive().is_err());
            assert_eq!(
                snapshot.selected_bytes.as_deref(),
                Some(lock_bytes.as_slice())
            );
            Ok(())
        })
        .unwrap();
}

#[test]
fn public_package_store_installs_updates_and_removes_with_receipts() {
    use noko_pkg::package_store::{InstallSource, OperationOptions, PackageStore};

    let (dir, config) = fixture();
    let base = dir.path().canonicalize().unwrap();
    let packages = base.join("packages");
    let source = base.join("source");
    let store = PackageStore::new(
        config,
        SkillScope::Project {
            working_directory: &base,
        },
    );
    write_plugin(&source, "1.0.0", b"initial");
    let first = materialize::source(&source, &base, None).unwrap();
    let initial = [InstallSource {
        materialized: &first,
        expected_digest: first.inspection().digest(),
        branch: None,
    }];
    store
        .install(&initial, OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(
        fs::read(packages.join("fixture/payload")).unwrap(),
        b"initial"
    );
    let receipt_path = packages.join(".pkg-admissions/fixture.json");
    let old_receipt = fs::read(&receipt_path).unwrap();
    assert!(matches!(
        store.install(&initial, OperationOptions::default(), |_| false),
        Err(StoreError::AlreadyInstalled(name)) if name == "fixture"
    ));

    write_plugin(&source, "2.0.0", b"updated");
    let second = materialize::source(&source, &base, None).unwrap();
    let sources = [InstallSource {
        materialized: &second,
        expected_digest: second.inspection().digest(),
        branch: None,
    }];
    let updated = store
        .update("fixture", &sources, OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(
        updated.lock.packages["fixture"].version.as_deref(),
        Some("2.0.0")
    );
    assert_eq!(
        fs::read(packages.join("fixture/payload")).unwrap(),
        b"updated"
    );
    assert_ne!(fs::read(&receipt_path).unwrap(), old_receipt);

    let removed = store.remove("fixture").unwrap();
    assert!(removed.lock.packages.is_empty());
    assert!(!packages.join("fixture").exists());
    assert!(!receipt_path.exists());
    assert!(!packages.join(".pkg-txn.json").exists());
    assert!(packages.join(".packages.lock").is_file());
}

#[test]
fn public_install_bootstraps_only_after_verified_preflight() {
    use noko_pkg::package_store::{InstallSource, OperationOptions, PackageStore};

    for existing_layout in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let project = dir.path().canonicalize().unwrap();
        let admin = project.join("admin");
        fs::create_dir(&admin).unwrap();
        let scope = project.join(".noko");
        let source = project.join("source");
        write_plugin(&source, "1.0.0", b"fresh project");
        let materialized = materialize::source(&source, &project, None).unwrap();
        let store = PackageStore::new(
            StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
            SkillScope::Project {
                working_directory: &project,
            },
        );
        let wrong = format!("sha256:{}", "0".repeat(64));
        let rejected = [InstallSource {
            materialized: &materialized,
            expected_digest: &wrong,
            branch: None,
        }];
        assert!(matches!(
            store.install(&rejected, OperationOptions::default(), |_| false),
            Err(StoreError::Plan(_))
        ));
        assert!(!scope.exists());
        assert_eq!(fs::read_dir(&admin).unwrap().count(), 0);
        if existing_layout {
            fs::create_dir_all(scope.join("packages")).unwrap();
        }
        let verified = [InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        }];
        store
            .install(&verified, OperationOptions::default(), |_| false)
            .unwrap();
        assert_eq!(
            fs::read(scope.join("packages/fixture/payload")).unwrap(),
            b"fresh project"
        );
        assert!(
            scope
                .join("packages/.pkg-admissions/fixture.json")
                .is_file()
        );
        assert!(admin.join("noko-lock.json").is_file());
        assert!(!scope.join("noko-lock.json").exists());
    }
}

#[test]
fn public_ci_rejects_replaced_portable_lock_root() {
    use noko_pkg::package_store::{OperationOptions, PackageStore};

    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let packages = scope.join("packages");
    fs::create_dir_all(&packages).unwrap();
    fs::write(packages.join(".packages.lock"), b"guard").unwrap();
    let admin = project.join("admin");
    fs::create_dir(&admin).unwrap();
    let raw = LockFile::default().canonical_bytes().unwrap();
    fs::write(admin.join("noko-lock.json"), &raw).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope, admin.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    let requests = store.replay_requests(false).unwrap();
    let displaced = project.join("displaced");
    fs::rename(&admin, &displaced).unwrap();
    fs::create_dir(&admin).unwrap();
    fs::rename(
        displaced.join("noko-lock.json"),
        admin.join("noko-lock.json"),
    )
    .unwrap();
    assert!(matches!(
        store.ci(&requests, &[], OperationOptions::default(), |_| false),
        Err(StoreError::Changed)
    ));
    assert_eq!(fs::read(admin.join("noko-lock.json")).unwrap(), raw);
    assert_eq!(fs::read_dir(packages).unwrap().count(), 1);
}

#[test]
fn public_external_skill_updates_preserve_healthy_projection_and_require_explicit_overwrite() {
    use noko_pkg::package_store::{InstallSource, OperationOptions, PackageStore};
    use std::os::unix::fs::MetadataExt;

    let temporary = tempfile::tempdir().unwrap();
    let home = temporary.path().canonicalize().unwrap();
    let scope = home.join(".noko");
    let admin = home.join("admin");
    let codex = home.join("config/nested/codex");
    fs::create_dir(&admin).unwrap();
    fs::create_dir_all(&codex).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
        SkillScope::User {
            home_directory: &home,
            codex_home: Some(&codex),
        },
    );
    let source = home.join("source");
    let write = |version: &str| {
        fs::create_dir_all(source.join("assets")).unwrap();
        fs::write(source.join("assets/SKILL.md"), b"# Project fixture\n").unwrap();
        fs::write(
            source.join("workflow.json"),
            br#"{"id":"fixture","nodes":[]}"#,
        )
        .unwrap();
        let manifest_path = source.join("noko-package.json");
        let mut manifest = serde_json::json!({
            "name":"fixture",
            "version":version,
            "workflow":"workflow.json",
            "skills":[{"vendor":"codex","name":"sample","sourcePath":"assets/SKILL.md"}],
            "integrity":{
                "algorithm":"sha256",
                "format":noko_pkg::manifest::INTEGRITY_FORMAT,
                "digest":format!("sha256:{}", "0".repeat(64))
            }
        });
        fs::write(&manifest_path, serde_json::to_vec(&manifest).unwrap()).unwrap();
        let digest = noko_pkg::integrity::inspect_package(&source)
            .unwrap()
            .digest()
            .to_owned();
        manifest["integrity"]["digest"] = digest.into();
        fs::write(&manifest_path, serde_json::to_vec(&manifest).unwrap()).unwrap();
    };

    write("1.0.0");
    let first = materialize::source(&source, &home, None).unwrap();
    let initial = [InstallSource {
        materialized: &first,
        expected_digest: first.inspection().digest(),
        branch: None,
    }];
    store
        .install(&initial, OperationOptions::default(), |_| false)
        .unwrap();
    let live = codex.join("skills/sample/SKILL.md");
    let identity = fs::metadata(&live).unwrap().ino();
    assert_eq!(fs::read(&live).unwrap(), b"# Project fixture\n");
    assert!(!home.join(".codex").exists());

    let requests = store.replay_requests(false).unwrap();
    store
        .ci(&requests, &[&first], OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(fs::metadata(&live).unwrap().ino(), identity);

    write("2.0.0");
    let second = materialize::source(&source, &home, None).unwrap();
    let updated = [InstallSource {
        materialized: &second,
        expected_digest: second.inspection().digest(),
        branch: None,
    }];
    store
        .update("fixture", &updated, OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(fs::metadata(&live).unwrap().ino(), identity);

    fs::write(&live, b"local modification\n").unwrap();
    let neighbor = codex.join("skills/unrelated");
    fs::create_dir(&neighbor).unwrap();
    fs::write(neighbor.join("SKILL.md"), b"unrelated").unwrap();
    let lock = fs::read(admin.join("noko-lock.json")).unwrap();
    let requests = store.replay_requests(false).unwrap();
    assert!(matches!(
        store.ci(&requests, &[&second], OperationOptions::default(), |_| {
            false
        }),
        Err(StoreError::Skill(
            noko_pkg::skills::SkillError::DestinationExists(_)
        ))
    ));
    assert_eq!(fs::read(&live).unwrap(), b"local modification\n");
    assert_eq!(fs::read(admin.join("noko-lock.json")).unwrap(), lock);

    let overwrite = OperationOptions {
        overwrite: true,
        ..OperationOptions::default()
    };
    store
        .ci(&requests, &[&second], overwrite, |_| false)
        .unwrap();
    assert_eq!(fs::read(live).unwrap(), b"# Project fixture\n");
    assert_eq!(fs::read(neighbor.join("SKILL.md")).unwrap(), b"unrelated");
    assert_eq!(fs::read(admin.join("noko-lock.json")).unwrap(), lock);
    assert!(!scope.join("packages/.pkg-txn.json").exists());
}

#[test]
fn public_replay_keeps_exact_bytes_then_changed_update_rewrites_the_lock() {
    use noko_pkg::installed::InstalledReader;
    use noko_pkg::package_store::{InstallSource, OperationOptions, PackageStore};
    use noko_registry::catalog::CatalogScope;
    use std::os::unix::fs::MetadataExt;

    let temporary = tempfile::tempdir().unwrap();
    let project = temporary.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let packages = scope.join("packages");
    let admin = project.join("admin");
    fs::create_dir_all(&packages).unwrap();
    fs::create_dir(&admin).unwrap();
    fs::write(packages.join(".packages.lock"), b"persistent guard").unwrap();
    let source = project.join("source");
    write_plugin(&source, "1.0.0", b"first install");
    let first = materialize::source(&source, &project, None).unwrap();
    let plan = plan_upsert(
        &LockFile::default(),
        &[Candidate {
            registry: None,
            inspection: first.inspection(),
            source: first.source().clone(),
            branch: None,
            expected_digest: first.inspection().digest(),
        }],
    )
    .unwrap();
    let padded = [b"\n  ".as_slice(), &plan.lock_bytes, b"  \n"].concat();
    let canonical = admin.join("noko-lock.json");
    fs::write(&canonical, &padded).unwrap();
    let identity = fs::metadata(&canonical).unwrap().ino();
    let ignored = admin.join("riela-lock.json");
    fs::write(&ignored, b"ignored lock").unwrap();
    let ignored_identity = fs::metadata(&ignored).unwrap().ino();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope, admin.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    let requests = store.replay_requests(false).unwrap();
    store
        .ci(&requests, &[&first], OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(fs::read(&canonical).unwrap(), padded);
    assert_eq!(fs::metadata(&canonical).unwrap().ino(), identity);
    assert_eq!(
        fs::read(packages.join("fixture/payload")).unwrap(),
        b"first install"
    );

    write_plugin(&source, "2.0.0", b"canonical update");
    let second = materialize::source(&source, &project, None).unwrap();
    let replacements = [InstallSource {
        materialized: &second,
        expected_digest: second.inspection().digest(),
        branch: None,
    }];
    store
        .update(
            "fixture",
            &replacements,
            OperationOptions::default(),
            |_| false,
        )
        .unwrap();
    assert_eq!(fs::read(&ignored).unwrap(), b"ignored lock");
    assert_eq!(fs::metadata(&ignored).unwrap().ino(), ignored_identity);
    assert_eq!(
        fs::read(packages.join("fixture/payload")).unwrap(),
        b"canonical update"
    );
    let updated = fs::read(&canonical).unwrap();
    let lock = LockFile::decode(&updated).unwrap();
    assert_eq!(lock.packages["fixture"].version.as_deref(), Some("2.0.0"));
    assert!(!packages.join(".pkg-txn.json").exists());

    // A trusted lock under the retired name grants no installed admission.
    let reader = InstalledReader::new(packages, admin);
    assert!(reader.inspect("fixture", CatalogScope::Project).is_ok());
    fs::rename(&canonical, &ignored).unwrap();
    assert!(reader.inspect("fixture", CatalogScope::Project).is_err());
    assert_eq!(fs::read(&ignored).unwrap(), updated);
}

#[test]
fn public_install_never_recreates_missing_persistent_lock_over_transaction_evidence() {
    use noko_fsafe::Root;
    use noko_pkg::package_store::{InstallSource, OperationOptions, PackageStore};
    use std::os::unix::fs::MetadataExt;

    for (area, name) in [
        ("packages", ".pkg-txn.json"),
        (
            "packages",
            ".pkg-txn-stage-00000000-0000-4000-8000-000000000001",
        ),
        (
            "packages",
            ".pkg-txn-prepared-00000000-0000-4000-8000-000000000001",
        ),
        (
            "packages",
            ".noko-pkg-stage-00000000-0000-4000-8000-000000000001",
        ),
        ("packages", ".pkg-admissions"),
        (
            "admin",
            ".noko-lock-backup-00000000-0000-4000-8000-000000000001.json",
        ),
    ] {
        let temporary = tempfile::tempdir().unwrap();
        let project = temporary.path().canonicalize().unwrap();
        let scope = project.join(".noko");
        let packages = scope.join("packages");
        let admin = project.join("admin");
        fs::create_dir_all(&packages).unwrap();
        fs::create_dir(&admin).unwrap();
        fs::create_dir(packages.join("neighbor")).unwrap();
        fs::write(packages.join("neighbor/untouched"), b"installed neighbor").unwrap();
        let evidence_root = if area == "packages" {
            &packages
        } else {
            &admin
        };
        let evidence = evidence_root.join(name);
        if name == ".pkg-admissions" {
            std::os::unix::fs::symlink(&admin, &evidence).unwrap();
        } else if name.starts_with(".noko-pkg-stage-") {
            fs::create_dir(&evidence).unwrap();
        } else {
            fs::write(&evidence, b"pending transaction evidence").unwrap();
        }

        let source = project.join("source");
        write_plugin(&source, "1.0.0", b"verified new package");
        let materialized = materialize::source(&source, &project, None).unwrap();
        let sources = [InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        }];
        let store = PackageStore::new(
            StoreConfig::with_lockfile_root(scope, admin.clone()),
            SkillScope::Project {
                working_directory: &project,
            },
        );
        let packages_root = Root::open(&packages, true, None).unwrap();
        let admin_root = Root::open(&admin, true, None).unwrap();
        let package_entries = packages_root.names_at("").unwrap();
        let admin_entries = admin_root.names_at("").unwrap();
        let evidence_stat = fs::symlink_metadata(&evidence).unwrap();
        let original_bytes = evidence_stat
            .is_file()
            .then(|| fs::read(&evidence).unwrap());
        let original_link = evidence_stat
            .is_symlink()
            .then(|| fs::read_link(&evidence).unwrap());
        let options = OperationOptions {
            overwrite: true,
            ..OperationOptions::default()
        };
        assert!(
            matches!(
                store.install(&sources, options, |_| false),
                Err(StoreError::AmbiguousPackageTransaction)
            ),
            "unexpected bootstrap result for {name}"
        );
        assert_eq!(packages_root.names_at("").unwrap(), package_entries);
        assert_eq!(admin_root.names_at("").unwrap(), admin_entries);
        assert_eq!(
            fs::symlink_metadata(&evidence).unwrap().modified().unwrap(),
            evidence_stat.modified().unwrap()
        );
        let subsequent = fs::symlink_metadata(&evidence).unwrap();
        assert_eq!(subsequent.ino(), evidence_stat.ino());
        if let Some(bytes) = original_bytes {
            assert_eq!(fs::read(&evidence).unwrap(), bytes);
        }
        if let Some(target) = original_link {
            assert_eq!(fs::read_link(&evidence).unwrap(), target);
        }
        assert!(!packages.join(".packages.lock").exists());
        assert!(!packages.join("fixture").exists());
        assert!(!admin.join("noko-lock.json").exists());
        assert_eq!(
            fs::read(packages.join("neighbor/untouched")).unwrap(),
            b"installed neighbor"
        );
    }
}
