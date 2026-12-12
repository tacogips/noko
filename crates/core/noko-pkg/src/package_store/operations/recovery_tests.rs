use super::*;
use std::fs;

#[test]
fn package_store_db_sync_hook_lifecycle() {
    use std::sync::Mutex;

    struct Hook {
        events: Mutex<Vec<&'static str>>,
        scope: std::path::PathBuf,
    }
    impl crate::PackageDbSyncHook for Hook {
        fn prepare_intent(
            &self,
            guard: &StoreGuard,
            context: &crate::DbSyncPrepareContext,
        ) -> Result<Option<crate::DbSyncIntent>, String> {
            guard.require_current_lock().unwrap();
            assert_eq!(context.canonical_store_root, self.scope);
            match context.operation {
                crate::DbSyncOperation::Install { .. } | crate::DbSyncOperation::Update => {
                    assert_eq!(context.staged_packages.len(), 1);
                    assert_eq!(context.staged_packages[0].name, "fixture");
                    assert!(context.staged_packages[0].staged_root_path.is_dir());
                    assert!(context.removed_packages.is_empty());
                }
                crate::DbSyncOperation::Remove => {
                    assert!(context.staged_packages.is_empty());
                    assert_eq!(context.removed_packages, vec!["fixture".to_owned()]);
                }
            }
            self.events.lock().unwrap().push("prepare");
            Ok(Some(crate::DbSyncIntent {
                sync_tx_id: "sync".into(),
                target_db_authority_id: "authority".into(),
                target_db_path: "/database".into(),
                intent_digest: "digest".into(),
                store_scope: "project".into(),
                canonical_store_root: self.scope.to_string_lossy().into_owned(),
                after_lock_digest: context.after_lock_digest.clone(),
            }))
        }
        fn verify_recovery_authority(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            panic!("unexpected recovery")
        }
        fn on_roll_forward(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            let bytes = fs::read(self.scope.join("packages/.pkg-txn.json")).unwrap();
            let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
            assert!(
                String::from_utf8_lossy(&bytes).contains("SyncingDb"),
                "{value}"
            );
            self.events.lock().unwrap().push("forward");
            Ok(())
        }
        fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            panic!("unexpected rollback")
        }
        fn on_clean_store_startup(&self, root: &std::path::Path) -> Result<(), String> {
            assert_eq!(root, self.scope);
            self.events.lock().unwrap().push("clean");
            Ok(())
        }
    }

    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let admin = project.join("admin");
    let source = project.join("source");
    fs::create_dir(&admin).unwrap();
    fs::create_dir(&source).unwrap();
    let write_version = |version: &str| {
        fs::write(
            source.join("noko-plugin.toml"),
            format!("id='fixture'\nname='Fixture'\nversion='{version}'\n"),
        )
        .unwrap()
    };
    write_version("1.0.0");
    let first = crate::materialize::source(&source, &project, None).unwrap();
    let hook = Hook {
        events: Mutex::new(Vec::new()),
        scope: scope.clone(),
    };
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .with_db_sync_hook(&hook);
    let assert_commit = || {
        assert_eq!(
            &*hook.events.lock().unwrap(),
            &["clean", "prepare", "forward"]
        );
        hook.events.lock().unwrap().clear();
        assert!(!scope.join("packages/.pkg-txn.json").exists());
    };
    store
        .install(
            &[InstallSource {
                materialized: &first,
                expected_digest: first.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| true,
        )
        .unwrap();
    assert_commit();
    let initial_lock = fs::read(admin.join("noko-lock.json")).unwrap();
    write_version("2.0.0");
    let second = crate::materialize::source(&source, &project, None).unwrap();
    store
        .update(
            "fixture",
            &[InstallSource {
                materialized: &second,
                expected_digest: second.inspection().digest(),
                branch: None,
            }],
            OperationOptions::default(),
            |_| true,
        )
        .unwrap();
    assert_commit();
    let updated_lock = fs::read(admin.join("noko-lock.json")).unwrap();
    assert_ne!(initial_lock, updated_lock);
    let requests = store.replay_requests(false).unwrap();
    store
        .ci(&requests, &[&second], OperationOptions::default(), |_| true)
        .unwrap();
    assert_commit();
    assert_eq!(
        fs::read(admin.join("noko-lock.json")).unwrap(),
        updated_lock
    );
    store.remove("fixture").unwrap();
    assert_commit();
    assert!(!scope.join("packages/fixture").exists());
}

#[test]
fn clean_startup_hook_receives_canonical_scope_root() {
    struct Hook(std::sync::Mutex<Option<std::path::PathBuf>>);
    impl crate::PackageDbSyncHook for Hook {
        fn prepare_intent(
            &self,
            _: &StoreGuard,
            _: &crate::DbSyncPrepareContext,
        ) -> Result<Option<crate::DbSyncIntent>, String> {
            Ok(None)
        }
        fn verify_recovery_authority(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            Ok(())
        }
        fn on_roll_forward(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            Ok(())
        }
        fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            Ok(())
        }
        fn on_clean_store_startup(&self, root: &std::path::Path) -> Result<(), String> {
            *self.0.lock().unwrap() = Some(root.to_path_buf());
            Ok(())
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    fs::create_dir_all(scope.join("packages")).unwrap();
    let hook = Hook(std::sync::Mutex::new(None));
    let store = PackageStore::new(
        StoreConfig::new(scope.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .with_db_sync_hook(&hook);
    let scope_root = Root::open(&scope, true, None).unwrap();
    let guard = StoreGuard::exclusive(scope_root.open_dir("packages").unwrap()).unwrap();
    store.recover(&scope_root, &scope_root, &guard).unwrap();
    assert_eq!(
        hook.0.lock().unwrap().as_deref(),
        Some(scope.canonicalize().unwrap().as_path())
    );
}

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
        db_sync_intent: None,
        lock_changed: true,
        before_lock_digest: None,
        after_lock_digest: raw_digest(&plan.lock_bytes),
        lock_authority: Some(LockAuthority {
            root: admin.to_str().unwrap().into(),
            selector: LockSelector::Canonical,
            legacy_source_digest: None,
        }),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets: vec![target],
    };
    store_txn::TransactionRoots::new(&scope_root, &lock_root, LockSelector::Canonical)
        .with_skill_scope(SkillScope::Project {
            working_directory: &project,
        })
        .bind_flat_authority(&guard, &mut record, &authorized)
        .unwrap();
    struct DeniedHook;
    impl crate::PackageDbSyncHook for DeniedHook {
        fn prepare_intent(
            &self,
            _: &StoreGuard,
            _: &crate::DbSyncPrepareContext,
        ) -> Result<Option<crate::DbSyncIntent>, String> {
            unreachable!()
        }
        fn verify_recovery_authority(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            Err("database authority mismatch".into())
        }
        fn on_roll_forward(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            unreachable!()
        }
        fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            unreachable!()
        }
        fn on_clean_store_startup(&self, _: &std::path::Path) -> Result<(), String> {
            unreachable!()
        }
    }
    record.db_sync_intent = Some(crate::DbSyncIntent {
        sync_tx_id: "sync".into(),
        target_db_authority_id: "authority".into(),
        target_db_path: "/database".into(),
        intent_digest: "digest".into(),
        store_scope: "project".into(),
        canonical_store_root: scope.to_string_lossy().into_owned(),
        after_lock_digest: record.after_lock_digest.clone(),
    });
    store_txn::persist_journal(&guard, &record, &authorized).unwrap();
    let denied_journal = fs::read(packages.join(".pkg-txn.json")).unwrap();
    assert!(matches!(
        recover_transaction(
            &scope_root,
            &lock_root,
            &guard,
            &authorized,
            LockSelector::Canonical,
            SkillScope::Project { working_directory: &project },
            Some(&DeniedHook),
        ),
        Err(StoreError::Transaction(message)) if message == "database authority mismatch"
    ));
    assert_eq!(
        fs::read(packages.join(".pkg-txn.json")).unwrap(),
        denied_journal
    );
    record.db_sync_intent = None;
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
    store_txn::TransactionRoots::new(&mutation.scope, &mutation.lockfile, LockSelector::Canonical)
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

#[test]
fn public_writable_reopen_recovers_interrupted_legacy_removal() {
    use std::os::unix::fs::MetadataExt;
    const LEGACY: &[u8] = br#"{"lockfileVersion":1,"generatedBy":"riela","packages":{"alpha":{"name":"alpha","kind":"node-addon","checksum":"old","checksumAlgorithm":"md5","source":{"kind":"github","gitRevision":"0123456789012345678901234567890123456789"},"dependencies":[],"addons":[{"name":"legacy","version":"1"}]}}}"#;
    const PAYLOAD: &[u8] = b"opaque legacy package bytes";
    const RECEIPT: &[u8] = b"opaque legacy receipt bytes";

    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let admin = project.join("admin");
    fs::create_dir(&scope).unwrap();
    fs::create_dir(&admin).unwrap();
    let scope_root = Root::open(&scope, true, None).unwrap();
    let lock_root = Root::open(&admin, true, None).unwrap();
    scope_root.mkdir_at("packages", 0o700).unwrap();
    let packages = scope_root.open_dir("packages").unwrap();
    packages.mkdir_at("alpha", 0o700).unwrap();
    packages
        .write_atomic("alpha/payload", PAYLOAD, 0o600)
        .unwrap();
    packages.mkdir_at(".pkg-admissions", 0o700).unwrap();
    packages
        .write_atomic(".pkg-admissions/alpha.json", RECEIPT, 0o600)
        .unwrap();
    lock_root
        .write_atomic("riela-lock.json", LEGACY, 0o600)
        .unwrap();
    let legacy_path = admin.join("riela-lock.json");
    let legacy_inode = fs::metadata(&legacy_path).unwrap().ino();
    assert!(
        LockFile::decode(LEGACY).unwrap().packages["alpha"]
            .trusted_digest()
            .is_err()
    );

    let skills = SkillScope::Project {
        working_directory: &project,
    };
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope.clone(), admin.clone()),
        skills,
    );
    drop(StoreGuard::exclusive(packages).unwrap());
    let mutation = store.begin(false).unwrap();
    assert_eq!(mutation.before.selected_name, Some("riela-lock.json"));
    let plan = mutation.before.plan_remove("alpha").unwrap();
    let (mut record, authorized) = removal_record(&mutation, "alpha", &plan.lock_bytes).unwrap();
    assert_eq!(record.targets.len(), 2);
    assert_eq!(record.before_lock_digest, None);
    assert_eq!(
        record
            .lock_authority
            .as_ref()
            .unwrap()
            .legacy_source_digest
            .as_deref(),
        Some(raw_digest(LEGACY).as_str())
    );
    store_txn::TransactionRoots::new(&mutation.scope, &mutation.lockfile, LockSelector::Canonical)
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
    mutation
        .lockfile
        .write_atomic(&lock_stage, &plan.lock_bytes, 0o600)
        .unwrap();
    mutation.lockfile.sync_dir(SyncMode::FullBarrier).unwrap();
    store_txn::persist_journal(&mutation.guard, &record, &authorized).unwrap();
    record.phase = Phase::ApplyingTrees;
    store_txn::persist_journal(&mutation.guard, &record, &authorized).unwrap();
    // Reproduce the durable engine boundary after the live-to-backup moves,
    // before publication of the changed canonical lock.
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
    let bytes_and_inode =
        |path: &std::path::Path| (fs::read(path).unwrap(), fs::metadata(path).unwrap().ino());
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
        assert_eq!(fs::read(&receipt).unwrap(), RECEIPT);
        for (layout, identity) in layouts.iter().zip(&ids) {
            assert!(matches!(layout.parent.stat_at(&layout.live), Err(error) if missing(&error)));
            assert_eq!(
                layout.parent.stat_at(&layout.backup).unwrap().info.identity,
                *identity
            );
        }
        assert!(!admin.join("noko-lock.json").exists());
    };
    let changed_legacy = [LEGACY, b"\n"].concat();
    fs::write(&legacy_path, &changed_legacy).unwrap();
    assert_rejection_preserves(PAYLOAD);
    assert_eq!(
        bytes_and_inode(&legacy_path),
        (changed_legacy, legacy_inode)
    );

    fs::write(&legacy_path, LEGACY).unwrap();
    fs::write(&payload, b"changed raw tree").unwrap();
    assert_rejection_preserves(b"changed raw tree");
    assert_eq!(
        bytes_and_inode(&legacy_path),
        (LEGACY.to_vec(), legacy_inode)
    );
    fs::write(&payload, PAYLOAD).unwrap();

    for _ in 0..2 {
        store
            .read(true, |_, _, guard, lock| {
                assert_eq!(lock.selected_name, Some("riela-lock.json"));
                assert_eq!(lock.selected_bytes.as_deref(), Some(LEGACY));
                assert_eq!(guard.root().read_file("alpha/payload", 64)?, PAYLOAD);
                assert_eq!(
                    guard.root().read_file(".pkg-admissions/alpha.json", 64)?,
                    RECEIPT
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
        assert_eq!(
            bytes_and_inode(&legacy_path),
            (LEGACY.to_vec(), legacy_inode)
        );
        assert!(!journal.exists());
        assert!(!staged_lock.exists());
        assert!(!admin.join("noko-lock.json").exists());
    }
}
