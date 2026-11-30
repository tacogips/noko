use super::*;
use noko_fsafe::Root;
use std::os::unix::fs::{PermissionsExt, symlink};

fn private_dir(path: &std::path::Path) {
    std::fs::create_dir(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn journal_roundtrip_replacement_and_dedicated_sweep() {
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let guard = StoreGuard::exclusive(root).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    persist_journal(&guard, &record, &allowed).unwrap();
    let bytes = std::fs::read(dir.path().join(JOURNAL_NAME)).unwrap();
    assert_eq!(pkgtxn::decode(&bytes, &allowed).unwrap(), record);
    record.phase = pkgtxn::Phase::CommittingLock;
    persist_journal(&guard, &record, &allowed).unwrap();
    let bytes = std::fs::read(dir.path().join(JOURNAL_NAME)).unwrap();
    assert_eq!(pkgtxn::decode(&bytes, &allowed).unwrap(), record);
    let orphan = format!(".pkg-txn-stage-{}", uuid::Uuid::new_v4());
    std::fs::create_dir(dir.path().join(&orphan)).unwrap();
    std::fs::set_permissions(
        dir.path().join(&orphan),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::write(dir.path().join(".pkg-txn.json.tmp-unrelated"), b"keep").unwrap();
    sweep_journal_temps(&guard).unwrap();
    assert!(!dir.path().join(orphan).exists());
    assert!(dir.path().join(".pkg-txn.json.tmp-unrelated").exists());
}

#[test]
fn journal_rejects_symlink_and_shared_guard() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap();
    let guard = StoreGuard::exclusive(Root::open(&path, true, None).unwrap()).unwrap();
    let (record, allowed) = crate::pkgtxn::tests::fixture();
    symlink("unrelated", path.join(JOURNAL_NAME)).unwrap();
    assert!(persist_journal(&guard, &record, &allowed).is_err());
    std::fs::remove_file(path.join(JOURNAL_NAME)).unwrap();
    drop(guard);
    let shared = StoreGuard::shared(Root::open(&path, true, None).unwrap()).unwrap();
    assert!(persist_journal(&shared, &record, &allowed).is_err());
    assert!(sweep_journal_temps(&shared).is_err());
}
#[test]
fn classification_distinguishes_absent_lock_from_empty_and_symlink() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.before_lock_digest = None;
    record.targets[0].before_digest = None;
    record.phase = pkgtxn::Phase::Preparing;
    let classify = || classify_recovery(&guard, &scope, &record, &allowed, |_, _| Ok(None));
    assert!(matches!(
        classify().unwrap(),
        crate::pkgtxn_recover::Recovery::RollBack(_)
    ));
    std::fs::write(dir.path().join("noko-lock.json"), b"").unwrap();
    assert!(classify().is_err());
    let mut malformed_record = record.clone();
    malformed_record.before_lock_digest = Some(format!(
        "sha256:{}",
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    ));
    assert!(
        classify_recovery(&guard, &scope, &malformed_record, &allowed, |_, _| Ok(None)).is_err()
    );
    std::fs::remove_file(dir.path().join("noko-lock.json")).unwrap();
    symlink("missing", dir.path().join("noko-lock.json")).unwrap();
    assert!(classify().is_err());
}
#[test]
fn rollback_vacates_replacement_and_retries_after_reopen() {
    use std::fmt::Write as _;
    fn hash(bytes: &[u8]) -> String {
        let mut out = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            write!(out, "{byte:02x}").unwrap();
        }
        out
    }
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.before_lock_digest = None;
    record.targets[0].before_digest = Some(hash(b"before"));
    record.targets[0].after_digest = Some(hash(b"after"));
    let backup = dir.path().join(&record.targets[0].backup_path);
    private_dir(backup.parent().unwrap());
    std::fs::write(&backup, b"before").unwrap();
    std::fs::write(dir.path().join("packages/foo"), b"after").unwrap();
    let observer = |root: &Root, path: &str| -> Result<Option<String>, TransactionError> {
        match root.read_file(path, 1024) {
            Ok(bytes) => Ok(Some(hash(&bytes))),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == io::ErrorKind::NotFound =>
            {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    };
    for _ in 0..2 {
        let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
        rollback_targets(&guard, &scope, &record, &allowed, observer).unwrap();
        drop(guard);
        assert_eq!(
            std::fs::read(dir.path().join("packages/foo")).unwrap(),
            b"before"
        );
    }
    assert!(!backup.exists());
}
#[test]
fn fresh_apply_commit_and_reopen() {
    use std::fmt::Write as _;
    fn hash(bytes: &[u8]) -> String {
        let mut out = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            write!(out, "{byte:02x}").unwrap();
        }
        out
    }
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.before_lock_digest = None;
    record.after_lock_digest = hash(br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#);
    record.targets[0].before_digest = None;
    record.targets[0].after_digest = Some(hash(b"new package"));
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    private_dir(dir.path().join(&stage).parent().unwrap());
    std::fs::write(dir.path().join(stage), b"new package").unwrap();
    std::fs::write(
        dir.path()
            .join(format!(".noko-lock-stage-{}.json", record.transaction_id)),
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#,
    )
    .unwrap();
    std::fs::set_permissions(
        dir.path()
            .join(format!(".noko-lock-stage-{}.json", record.transaction_id)),
        std::fs::Permissions::from_mode(0o600),
    )
    .unwrap();
    let observer = |root: &Root, path: &str| -> Result<Option<String>, TransactionError> {
        match root.read_file(path, 1024) {
            Ok(bytes) => Ok(Some(hash(&bytes))),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == io::ErrorKind::NotFound =>
            {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    };
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    persist_journal(&guard, &record, &allowed).unwrap();
    apply_targets(&guard, &scope, &mut record, &allowed, observer).unwrap();
    commit_targets(&guard, &scope, &mut record, &allowed, observer).unwrap();
    drop(guard);
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let saved = pkgtxn::decode(
        &std::fs::read(dir.path().join("packages/.pkg-txn.json")).unwrap(),
        &allowed,
    )
    .unwrap();
    assert_eq!(saved.phase, pkgtxn::Phase::Committed);
    assert!(matches!(
        classify_recovery(&guard, &scope, &saved, &allowed, observer).unwrap(),
        crate::pkgtxn_recover::Recovery::RollForward
    ));
    assert_eq!(
        std::fs::read(dir.path().join("noko-lock.json")).unwrap(),
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#
    );
    std::fs::write(dir.path().join("packages/unrelated"), b"keep").unwrap();
    retire(&guard, &scope, &saved, &allowed, observer).unwrap();
    assert!(!dir.path().join("packages/.pkg-txn.json").exists());
    assert!(
        !dir.path()
            .join(format!("packages/.noko-pkg-stage-{}", saved.transaction_id))
            .exists()
    );
    assert_eq!(
        std::fs::read(dir.path().join("packages/unrelated")).unwrap(),
        b"keep"
    );
}
#[test]
fn unchanged_lock_commits_through_journal() {
    use std::fmt::Write as _;
    fn hash(bytes: &[u8]) -> String {
        let mut out = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            write!(out, "{byte:02x}").unwrap();
        }
        out
    }
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    std::fs::write(
        dir.path().join("noko-lock.json"),
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#,
    )
    .unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.lock_changed = false;
    record.before_lock_digest = Some(hash(
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#,
    ));
    record.after_lock_digest = hash(br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#);
    record.targets[0].before_digest = None;
    record.targets[0].after_digest = Some(hash(b"projection"));
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    private_dir(dir.path().join(&stage).parent().unwrap());
    std::fs::write(dir.path().join(stage), b"projection").unwrap();
    let observer = |root: &Root, path: &str| -> Result<Option<String>, TransactionError> {
        match root.read_file(path, 1024) {
            Ok(bytes) => Ok(Some(hash(&bytes))),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == io::ErrorKind::NotFound =>
            {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    };
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    persist_journal(&guard, &record, &allowed).unwrap();
    apply_targets(&guard, &scope, &mut record, &allowed, observer).unwrap();
    assert!(matches!(
        classify_recovery(&guard, &scope, &record, &allowed, observer).unwrap(),
        crate::pkgtxn_recover::Recovery::RollBack(_)
    ));
    commit_targets(&guard, &scope, &mut record, &allowed, observer).unwrap();
    drop(guard);
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let saved = pkgtxn::decode(
        &std::fs::read(dir.path().join("packages/.pkg-txn.json")).unwrap(),
        &allowed,
    )
    .unwrap();
    assert_eq!(saved.phase, pkgtxn::Phase::Committed);
    assert!(matches!(
        classify_recovery(&guard, &scope, &saved, &allowed, observer).unwrap(),
        crate::pkgtxn_recover::Recovery::RollForward
    ));
    assert_eq!(
        std::fs::read(dir.path().join("noko-lock.json")).unwrap(),
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#
    );
}

#[test]
fn recovery_reopens_directory_replacement_and_rejects_tampered_backup() {
    use std::fmt::Write as _;
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let lock = br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#;
    std::fs::write(dir.path().join("noko-lock.json"), lock).unwrap();
    let mut digest = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, lock).as_ref() {
        write!(digest, "{byte:02x}").unwrap();
    }
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.lock_changed = false;
    record.before_lock_digest = Some(digest.clone());
    record.after_lock_digest = digest;
    std::fs::write(
        dir.path()
            .join(format!(".noko-lock-backup-{}.json", record.transaction_id)),
        lock,
    )
    .unwrap();
    std::fs::set_permissions(
        dir.path()
            .join(format!(".noko-lock-backup-{}.json", record.transaction_id)),
        std::fs::Permissions::from_mode(0o600),
    )
    .unwrap();
    let live = dir.path().join("packages/foo");
    std::fs::create_dir(&live).unwrap();
    std::fs::write(live.join("value"), b"before").unwrap();
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    private_dir(dir.path().join(&stage).parent().unwrap());
    std::fs::create_dir(dir.path().join(&stage)).unwrap();
    std::fs::write(dir.path().join(&stage).join("value"), b"after").unwrap();
    let observe = |root: &Root, path: &str| {
        crate::txn_target_digest::observe_target(root, path).map_err(|_| TransactionError::Unsafe)
    };
    record.targets[0].before_digest = observe(&scope, "packages/foo").unwrap();
    record.targets[0].after_digest = observe(&scope, &stage).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    persist_journal(&guard, &record, &allowed).unwrap();
    apply_targets(&guard, &scope, &mut record, &allowed, observe).unwrap();
    drop(guard);
    let backup = dir
        .path()
        .join(&record.targets[0].backup_path)
        .join("value");
    std::fs::write(&backup, b"tampered").unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    assert!(recover(&guard, &scope, &allowed).is_err());
    assert_eq!(std::fs::read(live.join("value")).unwrap(), b"after");
    assert!(dir.path().join("packages/.pkg-txn.json").exists());
    std::fs::write(&backup, b"before").unwrap();
    recover(&guard, &scope, &allowed).unwrap();
    assert_eq!(std::fs::read(live.join("value")).unwrap(), b"before");
    assert!(!dir.path().join("packages/.pkg-txn.json").exists());
}

#[test]
fn changed_lock_after_rename_reopens_and_recovers_forward() {
    use noko_fsafe::{FaultHooks, FaultPoint, FsafeError};
    use std::{fmt::Write as _, sync::Arc};
    struct FailLockRename;
    impl FaultHooks for FailLockRename {
        fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::AfterRename && path == "noko-lock.json" {
                return Err(FsafeError::FaultInjected(point, path.into()));
            }
            Ok(())
        }
    }
    let hash = |bytes: &[u8]| {
        let mut digest = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            write!(digest, "{byte:02x}").unwrap();
        }
        digest
    };
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let before = br#"{"lockfileVersion":1,"generatedBy":"before","packages":{}}"#;
    let after = br#"{"lockfileVersion":1,"generatedBy":"after","packages":{}}"#;
    std::fs::write(dir.path().join("noko-lock.json"), before).unwrap();
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.before_lock_digest = Some(hash(before));
    record.after_lock_digest = hash(after);
    record.lock_changed = true;
    let live = dir.path().join("packages/foo");
    std::fs::create_dir(&live).unwrap();
    std::fs::write(live.join("value"), b"before").unwrap();
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    private_dir(dir.path().join(&stage).parent().unwrap());
    std::fs::create_dir(dir.path().join(&stage)).unwrap();
    std::fs::write(dir.path().join(&stage).join("value"), b"after").unwrap();
    let path = dir.path().canonicalize().unwrap();
    let scope = Root::open(&path, true, Some(Arc::new(FailLockRename))).unwrap();
    record.targets[0].before_digest =
        crate::txn_target_digest::observe_target(&scope, "packages/foo").unwrap();
    record.targets[0].after_digest =
        crate::txn_target_digest::observe_target(&scope, &stage).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    assert!(execute(&guard, &scope, &mut record, &allowed, after).is_err());
    drop(guard);
    let scope = Root::open(&path, true, None).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    recover(&guard, &scope, &allowed).unwrap();
    assert_eq!(std::fs::read(live.join("value")).unwrap(), b"after");
    assert_eq!(
        std::fs::read(dir.path().join("noko-lock.json")).unwrap(),
        after
    );
    assert!(!dir.path().join("packages/.pkg-txn.json").exists());
}

#[test]
fn orphan_sweep_preflights_receipts_and_lock_before_removing_anything() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let id = uuid::Uuid::new_v4();
    let receipts = dir.path().join("packages/.pkg-admissions");
    private_dir(&receipts);
    let stage = receipts.join(format!(".noko-receipt-stage-{id}"));
    private_dir(&stage);
    let receipt = stage.join("foo.json");
    std::fs::write(&receipt, b"{}").unwrap();
    std::fs::set_permissions(&receipt, std::fs::Permissions::from_mode(0o600)).unwrap();
    let lock = dir.path().join(format!(".noko-lock-stage-{id}.json"));
    std::fs::write(
        &lock,
        br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#,
    )
    .unwrap();
    std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o600)).unwrap();
    let unrelated = receipts.join("unrelated.json");
    std::fs::write(&unrelated, b"keep").unwrap();
    std::fs::write(stage.join("unexpected"), b"keep").unwrap();
    assert!(orphans::sweep_package_orphans(&guard, &scope, "").is_err());
    assert!(stage.exists() && lock.exists());
    std::fs::remove_file(stage.join("unexpected")).unwrap();
    orphans::sweep_package_orphans(&guard, &scope, "").unwrap();
    assert!(!stage.exists() && !lock.exists());
    assert_eq!(std::fs::read(unrelated).unwrap(), b"keep");
}

#[test]
fn admitted_batch_publishes_package_and_detached_receipt() {
    use crate::{
        integrity::inspect_pinned_package,
        manifest::INTEGRITY_FORMAT,
        package_store::{StagedBatch, StagedPackage},
    };
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("packages")).unwrap();
    let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let id = uuid::Uuid::new_v4();
    let stage_dir = format!(".noko-pkg-stage-{id}");
    guard.root().mkdir_at(&stage_dir, 0o700).unwrap();
    let stage_path = format!("{stage_dir}/fixture");
    guard.root().mkdir_at(&stage_path, 0o700).unwrap();
    guard
        .root()
        .mkdir_at(&format!("{stage_path}/flows"), 0o700)
        .unwrap();
    guard
        .root()
        .mkdir_at(&format!("{stage_path}/flows/example"), 0o700)
        .unwrap();
    guard
        .root()
        .write_atomic(
            &format!("{stage_path}/flows/example/workflow.json"),
            br#"{"id":"example","nodes":[]}"#,
            0o600,
        )
        .unwrap();
    let manifest = |digest: &str| {
        serde_json::to_vec(&serde_json::json!({
        "name":"fixture", "version":"1.0.0", "workflowDirectory":"flows", "workflows":["example"],
        "integrity":{"algorithm":"sha256", "format":INTEGRITY_FORMAT, "digest":digest}
    })).unwrap()
    };
    guard
        .root()
        .write_atomic(
            &format!("{stage_path}/noko-package.json"),
            &manifest(&format!("sha256:{}", "0".repeat(64))),
            0o600,
        )
        .unwrap();
    let stage = guard.root().open_dir(&stage_path).unwrap();
    let digest = inspect_pinned_package(&stage).unwrap().digest().to_owned();
    guard
        .root()
        .write_atomic(
            &format!("{stage_path}/noko-package.json"),
            &manifest(&digest),
            0o600,
        )
        .unwrap();
    let lock = serde_json::to_vec(&serde_json::json!({"lockfileVersion":1,"generatedBy":"noko","packages":{"fixture":{
        "name":"fixture", "version":"1.0.0", "kind":"workflow", "integrity":{"algorithm":"sha256", "format":INTEGRITY_FORMAT, "digest":digest}, "source":{"kind":"installed"}
    }}})).unwrap();
    let entry = crate::lockfile::LockFile::decode(&lock)
        .unwrap()
        .packages
        .remove("fixture")
        .unwrap();
    let receipt =
        crate::installed::capture_admission_receipt(&guard, &scope, &stage, &entry).unwrap();
    let expected_receipt = receipt.bytes.clone();
    let mut batch = StagedBatch {
        assembly: None,
        transaction_id: id,
        packages: vec![StagedPackage {
            name: "fixture".into(),
            stage_path,
            live_path: "fixture".into(),
            before_digest: None,
            after_digest: digest,
            receipt,
        }],
        skills: vec![],
        scans: vec![],
    };
    batch.packages[0].receipt.bytes.push(b' ');
    assert!(execute_batch(&guard, &scope, &batch, &HashSet::new(), &lock).is_err());
    assert!(!dir.path().join("packages/.pkg-admissions").exists());
    batch.packages[0].receipt.bytes = expected_receipt.clone();
    execute_batch(&guard, &scope, &batch, &HashSet::new(), &lock).unwrap();
    assert!(
        dir.path()
            .join("packages/fixture/noko-package.json")
            .exists()
    );
    assert_eq!(
        std::fs::read(dir.path().join("packages/.pkg-admissions/fixture.json")).unwrap(),
        expected_receipt
    );
    assert!(!dir.path().join("packages/.pkg-txn.json").exists());
}
