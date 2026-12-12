use super::*;
use crate::{
    install_plan::{Candidate, plan_upsert},
    package_store::{PackageStore, StoreConfig, StoreError},
    pkgtxn::LockSelector,
    skills::SkillScope,
};
use std::fs;

#[test]
fn public_recovery_rejects_a_retired_inode_that_copies_the_expected_slot() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().canonicalize().unwrap();
    let scope_path = project.join(".noko");
    let lock_path = project.join("admin");
    let source = project.join("source");
    fs::create_dir_all(scope_path.join("packages")).unwrap();
    fs::create_dir(&lock_path).unwrap();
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
    let next = plan_upsert(&LockFile::default(), &[candidate]).unwrap();
    let scope = Root::open(&scope_path, true, None).unwrap();
    let lock = Root::open(&lock_path, true, None).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let skill_scope = SkillScope::Project {
        working_directory: &project,
    };
    let roots =
        TransactionRoots::new(&scope, &lock, LockSelector::Canonical).with_skill_scope(skill_scope);
    let id = uuid::Uuid::new_v4().to_string();
    let mut target = Target {
        kind: TargetKind::Package,
        live_path: "packages/fixture".into(),
        backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
        before_digest: None,
        after_digest: None,
    };
    let authorized = HashSet::from([target.live_path.clone()]);
    let layout = resolve_target(&scope, None, &id, &target, &authorized).unwrap();
    Root::open(materialized.root(), true, None)
        .unwrap()
        .copy_tree("", &layout.parent, &layout.stage)
        .unwrap();
    target.after_digest = observe_target(&layout.parent, &layout.stage).unwrap();
    let mut record = Record {
        transaction_id: id.clone(),
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: true,
        before_lock_digest: None,
        after_lock_digest: hash(&next.lock_bytes),
        lock_authority: Some(roots.authority().unwrap()),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets: vec![target],
    };
    let targets = prepare_authority(&guard, &roots, &mut record, &authorized).unwrap();
    let (lock_stage, _) = lock_artifact_names(&record);
    lock.write_atomic(&lock_stage, &next.lock_bytes, 0o600)
        .unwrap();

    let mut retirement = retirement_preflight(&record, &targets).unwrap();
    record.target_retirement =
        Some(txn_retirement::capture_seals(retirement.iter().map(|(_, plan)| plan)).unwrap());
    persist_journal(&guard, &record, &authorized).unwrap();
    for (parent, plan) in &mut retirement {
        plan.move_verified(parent).unwrap();
    }
    let package_root = guard.root();
    let journal = journal_bytes(&guard).unwrap().unwrap();
    let flock = guard.lock_identity();
    let bucket_name = txn_retirement::bucket_name(&id);
    let bucket = package_root.open_dir(&bucket_name).unwrap();
    let [retired]: [String; 1] = bucket.names_at("").unwrap().try_into().unwrap();
    let slot = retired.rsplitn(3, '-').nth(2).unwrap();
    let genuine = bucket.open_dir(&retired).unwrap().identity();
    let bucket_path = bucket.stable_path().unwrap();
    let saved = project.join("verified-retired-package");
    fs::rename(bucket_path.join(&retired), &saved).unwrap();
    bucket.mkdir_at("independent", 0o700).unwrap();
    let independent_root = bucket.open_dir("independent").unwrap();
    let independent = independent_root.identity();
    independent_root
        .write_atomic("sentinel", b"retain this", 0o600)
        .unwrap();
    let forged = format!("{slot}-{:016x}-{:016x}", independent.dev, independent.ino);
    bucket.rename_exclusive("independent", &forged).unwrap();
    drop(guard);

    let store = PackageStore::new(
        StoreConfig::with_lockfile_root(scope_path.clone(), lock_path.clone()),
        skill_scope,
    );
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| panic!(
            "foreign retired entry reached reader"
        )),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(bucket.open_dir(&forged).unwrap().identity(), independent);
    assert_eq!(
        bucket.read_file(&format!("{forged}/sentinel"), 32).unwrap(),
        b"retain this"
    );
    assert_eq!(Root::open(&saved, true, None).unwrap().identity(), genuine);
    assert_eq!(
        fs::read(scope_path.join("packages").join(JOURNAL_NAME)).unwrap(),
        journal
    );
    assert_eq!(
        fs::read(lock_path.join(&lock_stage)).unwrap(),
        next.lock_bytes
    );

    bucket.remove_sealed_tree(&forged).unwrap();
    fs::rename(&saved, bucket_path.join(&retired)).unwrap();
    store
        .read(true, |_, _, held, selected| {
            assert_eq!(held.lock_identity(), flock);
            assert!(selected.selected_name.is_none());
            Ok(())
        })
        .unwrap();
    assert!(!scope_path.join("packages").join(JOURNAL_NAME).exists());
    assert!(!scope_path.join("packages/fixture").exists());
    assert!(!bucket_path.exists());
    assert!(!lock_path.join(lock_stage).exists());
}
