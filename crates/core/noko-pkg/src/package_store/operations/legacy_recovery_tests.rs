use super::*;
use std::{fs, os::unix::fs::MetadataExt};

#[test]
fn prepared_canonical_migration_rejects_changed_legacy_bytes_before_cleanup() {
    let temporary = tempfile::tempdir().unwrap();
    let project = temporary.path().canonicalize().unwrap();
    let scope = project.join(".noko");
    let packages = scope.join("packages");
    let admin = project.join("admin");
    let source = project.join("source");
    fs::create_dir_all(&packages).unwrap();
    fs::create_dir(&admin).unwrap();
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
    let legacy_bytes = br#"{"lockfileVersion":1,"generatedBy":"riela","packages":{}}"#;
    let prior = LockFile::decode(legacy_bytes).unwrap();
    let next = crate::install_plan::plan_upsert(&prior, &[candidate]).unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let scope_root = Root::open(&scope, true, None).unwrap();
    let lock_root = Root::open(&admin, true, None).unwrap();
    let guard = StoreGuard::exclusive(scope_root.open_dir("packages").unwrap()).unwrap();
    let mut target = Target {
        kind: TargetKind::Package,
        live_path: "packages/fixture".into(),
        backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
        before_digest: None,
        after_digest: None,
    };
    let authorized = HashSet::from([target.live_path.clone()]);
    let layout =
        crate::txn_target_layout::resolve_target(&scope_root, None, &id, &target, &authorized)
            .unwrap();
    Root::open(materialized.root(), true, None)
        .unwrap()
        .copy_tree("", guard.root(), &layout.stage)
        .unwrap();
    target.after_digest = observe_target(guard.root(), &layout.stage).unwrap();
    let lock_stage = format!(".noko-lock-stage-{id}.json");
    lock_root
        .write_atomic(&lock_stage, &next.lock_bytes, 0o600)
        .unwrap();
    let legacy_path = admin.join("riela-lock.json");
    lock_root
        .write_atomic("riela-lock.json", legacy_bytes, 0o600)
        .unwrap();
    let mut record = Record {
        transaction_id: id,
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: true,
        before_lock_digest: None,
        after_lock_digest: raw_digest(&next.lock_bytes),
        lock_authority: Some(LockAuthority {
            root: admin.to_str().unwrap().into(),
            selector: LockSelector::Canonical,
            legacy_source_digest: Some(raw_digest(legacy_bytes)),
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
    store_txn::persist_journal(&guard, &record, &authorized).unwrap();
    drop(guard);

    let changed = serde_json::to_vec_pretty(
        &serde_json::from_slice::<serde_json::Value>(legacy_bytes).unwrap(),
    )
    .unwrap();
    assert_ne!(changed, legacy_bytes);
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&changed).unwrap(),
        serde_json::from_slice::<serde_json::Value>(legacy_bytes).unwrap()
    );
    fs::write(&legacy_path, &changed).unwrap();
    let legacy_inode = fs::metadata(&legacy_path).unwrap().ino();
    let journal = packages.join(".pkg-txn.json");
    let staged = packages.join(&layout.stage);
    let staged_lock = admin.join(&lock_stage);
    let journal_snapshot = (
        fs::metadata(&journal).unwrap().ino(),
        fs::read(&journal).unwrap(),
    );
    let staged_snapshot = (
        fs::metadata(&staged).unwrap().ino(),
        fs::read(staged.join("noko-plugin.toml")).unwrap(),
    );
    let lock_snapshot = (
        fs::metadata(&staged_lock).unwrap().ino(),
        fs::read(&staged_lock).unwrap(),
    );
    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope, admin.clone()),
        SkillScope::Project {
            working_directory: &project,
        },
    );
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| panic!(
            "ambiguous recovery reached callback"
        )),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(
        (
            fs::metadata(&journal).unwrap().ino(),
            fs::read(&journal).unwrap()
        ),
        journal_snapshot
    );
    assert_eq!(
        (
            fs::metadata(&staged).unwrap().ino(),
            fs::read(staged.join("noko-plugin.toml")).unwrap()
        ),
        staged_snapshot
    );
    assert_eq!(
        (
            fs::metadata(&staged_lock).unwrap().ino(),
            fs::read(&staged_lock).unwrap()
        ),
        lock_snapshot
    );
    assert!(!admin.join("noko-lock.json").exists());
    assert!(!packages.join("fixture").exists());

    fs::write(&legacy_path, legacy_bytes).unwrap();
    store
        .read(true, |_, _, _, recovered| {
            assert_eq!(recovered.selected_name, Some("riela-lock.json"));
            assert_eq!(
                recovered.selected_bytes.as_deref(),
                Some(legacy_bytes.as_slice())
            );
            Ok(())
        })
        .unwrap();
    assert_eq!(fs::metadata(&legacy_path).unwrap().ino(), legacy_inode);
    assert_eq!(fs::read(&legacy_path).unwrap(), legacy_bytes);
    for path in [
        journal,
        staged,
        staged_lock,
        admin.join("noko-lock.json"),
        packages.join("fixture"),
    ] {
        assert!(!path.exists(), "unexpected {}", path.display());
    }
}
