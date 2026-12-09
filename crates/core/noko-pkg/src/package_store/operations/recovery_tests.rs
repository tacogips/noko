use super::*;
use std::fs;

#[test]
fn public_writable_read_recovers_a_prepared_install_without_materializations() {
    let temporary = tempfile::tempdir().unwrap();
    let project = temporary.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let packages = scope.join("packages");
    fs::create_dir_all(&packages).unwrap();
    let admin = project.join("admin");
    fs::create_dir(&admin).unwrap();
    let source = project.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        b"id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    let materialized = crate::materialize::source(&source, &project, None).unwrap();
    let candidate = Candidate {
        registry: None,
        inspection: materialized.inspection(),
        source: materialized.source().clone(),
        branch: None,
        expected_digest: materialized.inspection().digest(),
    };
    let plan = crate::install_plan::plan_upsert(&LockFile::default(), &[candidate]).unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let guard = StoreGuard::exclusive(Root::open(&packages, true, None).unwrap()).unwrap();
    let identity = guard.lock_identity();
    let mut target = Target {
        kind: TargetKind::Package,
        live_path: "packages/fixture".into(),
        backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
        before_digest: None,
        after_digest: None,
    };
    let authorized = HashSet::from([target.live_path.clone()]);
    let scope_root = Root::open(&scope, true, None).unwrap();
    let layout =
        crate::txn_target_layout::resolve_target(&scope_root, None, &id, &target, &authorized)
            .unwrap();
    let staged_package = layout.stage;
    Root::open(materialized.root(), true, None)
        .unwrap()
        .copy_tree("", guard.root(), &staged_package)
        .unwrap();
    target.after_digest = observe_target(guard.root(), &staged_package).unwrap();
    let lock_stage = format!(".noko-lock-stage-{id}.json");
    let lock_root = Root::open(&admin, true, None).unwrap();
    lock_root
        .write_atomic(&lock_stage, &plan.lock_bytes, 0o600)
        .unwrap();
    let mut record = Record {
        transaction_id: id,
        phase: Phase::Preparing,
        lock_changed: true,
        before_lock_digest: None,
        after_lock_digest: raw_digest(&plan.lock_bytes),
        lock_authority: Some(LockAuthority {
            root: admin.to_str().unwrap().into(),
        }),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets: vec![target],
    };
    store_txn::TransactionRoots::new(&scope_root, &lock_root)
        .with_skill_scope(SkillScope::Project {
            working_directory: &project,
        })
        .bind_flat_authority(&guard, &mut record, &authorized)
        .unwrap();
    store_txn::persist_journal(&guard, &record, &authorized).unwrap();
    drop(guard);
    drop(materialized);
    fs::remove_dir_all(source).unwrap();

    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope, admin.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    assert!(matches!(
        store.read::<()>(false, |_, _, _, _| unreachable!()),
        Err(StoreError::PendingPackageTransaction)
    ));
    assert!(packages.join(".pkg-txn.json").is_file());
    assert!(packages.join(&staged_package).is_dir());
    assert!(admin.join(&lock_stage).is_file());

    let unrelated = LockFile::default().canonical_bytes().unwrap();
    lock_root
        .write_atomic(&lock_stage, &unrelated, 0o600)
        .unwrap();
    let journal_bytes = fs::read(packages.join(".pkg-txn.json")).unwrap();
    let staged_inode = Root::open(&packages.join(&staged_package), true, None)
        .unwrap()
        .identity();
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| unreachable!()),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(
        fs::read(packages.join(".pkg-txn.json")).unwrap(),
        journal_bytes
    );
    assert_eq!(fs::read(admin.join(&lock_stage)).unwrap(), unrelated);
    assert_eq!(
        Root::open(&packages.join(&staged_package), true, None)
            .unwrap()
            .identity(),
        staged_inode
    );
    assert!(!packages.join("fixture").exists());
    lock_root
        .write_atomic(&lock_stage, &plan.lock_bytes, 0o600)
        .unwrap();

    store
        .read(true, |_, _, held, after| {
            assert!(held.require_exclusive().is_err());
            assert_eq!(held.lock_identity(), identity);
            assert_eq!(after.selected_bytes, None);
            Ok(())
        })
        .unwrap();
    assert!(!packages.join(".pkg-txn.json").exists());
    assert!(!packages.join(staged_package).exists());
    assert!(!packages.join("fixture").exists());
    assert!(!admin.join(lock_stage).exists());
    assert!(!admin.join("noko-lock.json").exists());
}

#[test]
fn public_removal_reopens_after_the_last_authority_backup_was_retired() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let admin = project.join("admin");
    let source = project.join("source");
    fs::create_dir(&admin).unwrap();
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        b"id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    let package = crate::materialize::source(&source, &project, None).unwrap();
    let skill_scope = SkillScope::Project {
        working_directory: &project,
    };
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin),
        skill_scope,
    );
    store
        .install(
            &[InstallSource {
                materialized: &package,
                expected_digest: package.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| true,
        )
        .unwrap();
    let mutation = store.begin(false).unwrap();
    let plan = mutation.before.plan_remove("fixture").unwrap();
    let (mut record, authorized) = removal_record(&mutation, "fixture", &plan.lock_bytes).unwrap();
    store_txn::TransactionRoots::new(&mutation.scope, &mutation.lockfile)
        .with_skill_scope(skill_scope)
        .bind_flat_authority(&mutation.guard, &mut record, &authorized)
        .unwrap();

    // Simulate an interruption after the committed removal swept every backup.
    let layouts: Vec<_> = record
        .targets
        .iter()
        .map(|target| {
            crate::txn_target_layout::resolve_target(
                &mutation.scope,
                Some(skill_scope),
                &record.transaction_id,
                target,
                &authorized,
            )
            .unwrap()
        })
        .collect();
    for layout in &layouts {
        layout.parent.remove_sealed_tree(&layout.live).unwrap();
        layout.parent.sync_dir(SyncMode::FullBarrier).unwrap();
    }
    mutation
        .lockfile
        .write_atomic("noko-lock.json", &plan.lock_bytes, 0o600)
        .unwrap();
    record.phase = Phase::Committed;
    store_txn::persist_journal(&mutation.guard, &record, &authorized).unwrap();
    let lock_identity = mutation.guard.lock_identity();
    let journal = mutation
        .guard
        .root()
        .read_file(".pkg-txn.json", 16 * 1024 * 1024)
        .unwrap();
    drop(mutation);

    let first = &layouts[0];
    first.parent.mkdir_at(&first.backup, 0o700).unwrap();
    let unexpected = first.parent.open_dir(&first.backup).unwrap();
    unexpected
        .write_atomic("independent", b"retain me", 0o600)
        .unwrap();
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| panic!(
            "unverified residue reached reader"
        )),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(
        unexpected.read_file("independent", 32).unwrap(),
        b"retain me"
    );
    assert_eq!(
        fs::read(scope.join("packages/.pkg-txn.json")).unwrap(),
        journal
    );
    first.parent.remove_sealed_tree(&first.backup).unwrap();

    store
        .read(true, |_, _, held, lock| {
            assert_eq!(held.lock_identity(), lock_identity);
            assert_eq!(
                lock.selected_bytes.as_deref(),
                Some(plan.lock_bytes.as_slice())
            );
            assert!(lock.decoded_or_default()?.packages.is_empty());
            Ok(())
        })
        .unwrap();
    assert!(!scope.join("packages/.pkg-txn.json").exists());
    for layout in layouts {
        assert!(matches!(layout.parent.stat_at(&layout.live), Err(error) if missing(&error)));
    }
}

/// Install the `fixture` plugin into a fresh project with a separate lock root.
fn installed_fixture(
    project: &std::path::Path,
) -> (std::path::PathBuf, std::path::PathBuf, PackageStore<'_>) {
    let scope = project.join(".noko");
    let admin = project.join("admin");
    let source = project.join("source");
    fs::create_dir(&admin).unwrap();
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        b"id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    fs::write(source.join("payload"), PAYLOAD).unwrap();
    let package = crate::materialize::source(&source, project, None).unwrap();
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
        SkillScope::Project {
            working_directory: project,
        },
    );
    store
        .install(
            &[InstallSource {
                materialized: &package,
                expected_digest: package.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| true,
        )
        .unwrap();
    (scope, admin, store)
}

const PAYLOAD: &[u8] = b"fixture package bytes";

fn bytes_and_inode(path: &std::path::Path) -> (Vec<u8>, u64) {
    use std::os::unix::fs::MetadataExt;
    (fs::read(path).unwrap(), fs::metadata(path).unwrap().ino())
}

#[test]
fn public_writable_reopen_recovers_an_interrupted_removal() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let (scope, admin, store) = installed_fixture(&project);
    let skills = SkillScope::Project {
        working_directory: &project,
    };
    let lock_path = admin.join("noko-lock.json");
    let (before, lock_inode) = bytes_and_inode(&lock_path);
    let receipt_bytes = fs::read(scope.join("packages/.pkg-admissions/fixture.json")).unwrap();

    let mutation = store.begin(false).unwrap();
    let plan = mutation.before.plan_remove("fixture").unwrap();
    let (mut record, authorized) = removal_record(&mutation, "fixture", &plan.lock_bytes).unwrap();
    assert_eq!(record.targets.len(), 2);
    assert_eq!(record.before_lock_digest, Some(raw_digest(&before)));
    store_txn::TransactionRoots::new(&mutation.scope, &mutation.lockfile)
        .with_skill_scope(skills)
        .bind_flat_authority(&mutation.guard, &mut record, &authorized)
        .unwrap();
    let layouts: Vec<_> = record
        .targets
        .iter()
        .map(|target| {
            crate::txn_target_layout::resolve_target(
                &mutation.scope,
                Some(skills),
                &record.transaction_id,
                target,
                &authorized,
            )
            .unwrap()
        })
        .collect();
    let ids: Vec<_> = layouts
        .iter()
        .map(|layout| layout.parent.stat_at(&layout.live).unwrap().info.identity)
        .collect();
    let lock_stage = format!(".noko-lock-stage-{}.json", record.transaction_id);
    let lock_backup = format!(".noko-lock-backup-{}.json", record.transaction_id);
    for (name, bytes) in [(&lock_stage, &plan.lock_bytes), (&lock_backup, &before)] {
        mutation.lockfile.write_atomic(name, bytes, 0o600).unwrap();
    }
    mutation.lockfile.sync_dir(SyncMode::FullBarrier).unwrap();
    store_txn::persist_journal(&mutation.guard, &record, &authorized).unwrap();
    record.phase = Phase::ApplyingTrees;
    store_txn::persist_journal(&mutation.guard, &record, &authorized).unwrap();
    // Reproduce the durable engine boundary after the live-to-backup moves,
    // before publication of the changed lock.
    for layout in &layouts {
        layout
            .parent
            .rename_exclusive(&layout.live, &layout.backup)
            .unwrap();
        layout.parent.sync_dir(SyncMode::FullBarrier).unwrap();
    }
    drop(mutation);

    let journal = scope.join("packages/.pkg-txn.json");
    let staged_lock = admin.join(&lock_stage);
    let pending = bytes_and_inode(&journal);
    let stage = bytes_and_inode(&staged_lock);
    let payload = layouts[0]
        .parent_path
        .join(&layouts[0].backup)
        .join("payload");
    let receipt = layouts[1].parent_path.join(&layouts[1].backup);
    let assert_rejection_preserves = |expected_payload: &[u8]| {
        assert!(matches!(
            store.read::<()>(true, |_, _, _, _| panic!(
                "ambiguous recovery reached its callback"
            )),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert_eq!(bytes_and_inode(&journal), pending);
        assert_eq!(bytes_and_inode(&staged_lock), stage);
        assert_eq!(fs::read(&payload).unwrap(), expected_payload);
        assert_eq!(fs::read(&receipt).unwrap(), receipt_bytes);
        for (layout, identity) in layouts.iter().zip(&ids) {
            assert!(matches!(layout.parent.stat_at(&layout.live), Err(error) if missing(&error)));
            assert_eq!(
                layout.parent.stat_at(&layout.backup).unwrap().info.identity,
                *identity
            );
        }
    };
    let changed_lock = [before.as_slice(), b"\n"].concat();
    fs::write(&lock_path, &changed_lock).unwrap();
    assert_rejection_preserves(PAYLOAD);
    assert_eq!(bytes_and_inode(&lock_path), (changed_lock, lock_inode));

    fs::write(&lock_path, &before).unwrap();
    fs::write(&payload, b"changed raw tree").unwrap();
    assert_rejection_preserves(b"changed raw tree");
    assert_eq!(bytes_and_inode(&lock_path), (before.clone(), lock_inode));
    fs::write(&payload, PAYLOAD).unwrap();

    for _ in 0..2 {
        store
            .read(true, |_, _, guard, lock| {
                assert_eq!(lock.selected_bytes.as_deref(), Some(before.as_slice()));
                assert_eq!(guard.root().read_file("fixture/payload", 64)?, PAYLOAD);
                assert_eq!(
                    guard
                        .root()
                        .read_file(".pkg-admissions/fixture.json", 64 * 1024)?,
                    receipt_bytes
                );
                Ok(())
            })
            .unwrap();
        for (layout, identity) in layouts.iter().zip(&ids) {
            assert_eq!(
                layout.parent.stat_at(&layout.live).unwrap().info.identity,
                *identity
            );
            assert!(matches!(layout.parent.stat_at(&layout.backup), Err(error) if missing(&error)));
        }
        assert_eq!(bytes_and_inode(&lock_path), (before.clone(), lock_inode));
        assert!(!journal.exists());
        assert!(!staged_lock.exists());
        assert!(!admin.join(&lock_backup).exists());
    }
}

#[test]
fn removing_an_unpinned_entry_fails_before_any_journal_or_mutation() {
    for malformed in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let project = temp.path().canonicalize().unwrap();
        let (scope, admin, store) = installed_fixture(&project);
        let lock_path = admin.join("noko-lock.json");
        let mut lock = LockFile::decode(&fs::read(&lock_path).unwrap()).unwrap();
        let entry = lock.packages.get_mut("fixture").unwrap();
        if malformed {
            entry.integrity.as_mut().unwrap().digest = "sha256:short".into();
        } else {
            entry.integrity = None;
        }
        fs::write(&lock_path, lock.canonical_bytes().unwrap()).unwrap();
        let before = bytes_and_inode(&lock_path);
        let names = |path: &std::path::Path| {
            let mut names: Vec<_> = fs::read_dir(path)
                .unwrap()
                .map(|entry| entry.unwrap().file_name())
                .collect();
            names.sort();
            names
        };
        let packages = scope.join("packages");
        let receipts = packages.join(".pkg-admissions");
        let state = (names(&packages), names(&receipts), names(&admin));

        assert!(matches!(
            store.remove("fixture"),
            Err(StoreError::Lockfile(_))
        ));
        assert_eq!((names(&packages), names(&receipts), names(&admin)), state);
        assert!(!packages.join(".pkg-txn.json").exists());
        assert_eq!(bytes_and_inode(&lock_path), before);
        assert_eq!(fs::read(packages.join("fixture/payload")).unwrap(), PAYLOAD);
        store.read(true, |_, _, _, _| Ok(())).unwrap();
    }
}
