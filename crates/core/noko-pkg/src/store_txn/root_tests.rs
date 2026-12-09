use super::*;
use noko_fsafe::Root;
use std::fmt::Write as _;
use std::os::unix::fs::PermissionsExt;

fn digest(bytes: &[u8]) -> String {
    let mut out = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        write!(out, "{byte:02x}").unwrap();
    }
    out
}

/// Run one separate-lock-root transaction. A `replay` starts with the exact
/// lock bytes already present and must leave them untouched.
fn run_separate(replay: bool) {
    let dir = tempfile::tempdir().unwrap();
    let scope_path = dir.path().join("scope");
    let lock_path = dir.path().join("locks");
    std::fs::create_dir(&scope_path).unwrap();
    std::fs::create_dir(&lock_path).unwrap();
    std::fs::create_dir(scope_path.join("packages")).unwrap();
    let scope = Root::open(&scope_path.canonicalize().unwrap(), true, None).unwrap();
    let lock = Root::open(&lock_path.canonicalize().unwrap(), true, None).unwrap();
    let roots = TransactionRoots::new(&scope, &lock);
    let bytes = b"\n  {\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}  \n";
    let ignored = b"not a lockfile";
    std::fs::write(lock_path.join("riela-lock.json"), ignored).unwrap();
    if replay {
        std::fs::write(lock_path.join("noko-lock.json"), bytes).unwrap();
    }
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.before_lock_digest = replay.then(|| digest(bytes));
    record.after_lock_digest = digest(bytes);
    record.lock_changed = !replay;
    record.lock_authority = Some(roots.authority().unwrap());
    record.targets[0].before_digest = None;
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    std::fs::create_dir(scope_path.join(&stage).parent().unwrap()).unwrap();
    std::fs::set_permissions(
        scope_path.join(&stage).parent().unwrap(),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir(scope_path.join(&stage)).unwrap();
    std::fs::write(scope_path.join(&stage).join("data"), b"package").unwrap();
    record.targets[0].after_digest =
        crate::txn_target_digest::observe_target(&scope, &stage).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    let wrong_path = dir.path().join("wrong");
    std::fs::create_dir(&wrong_path).unwrap();
    let wrong = Root::open(&wrong_path.canonicalize().unwrap(), true, None).unwrap();
    let wrong_roots = TransactionRoots::new(&scope, &wrong);
    assert!(
        execute_with_roots(&guard, &wrong_roots, &mut record.clone(), &allowed, bytes).is_err()
    );
    assert!(!scope_path.join("packages/.pkg-txn.json").exists());
    assert!(!scope_path.join("packages/foo").exists());
    assert!(std::fs::read_dir(&wrong_path).unwrap().next().is_none());
    execute_with_roots(&guard, &roots, &mut record, &allowed, bytes).unwrap();
    drop(guard);
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    recover_with_roots(&guard, &roots, &allowed).unwrap();
    assert_eq!(
        std::fs::read(scope_path.join("packages/foo/data")).unwrap(),
        b"package"
    );
    assert!(!scope_path.join("noko-lock.json").exists());
    assert_eq!(
        std::fs::read(lock_path.join("noko-lock.json")).unwrap(),
        bytes
    );
    assert_eq!(
        std::fs::read(lock_path.join("riela-lock.json")).unwrap(),
        ignored
    );
}

#[test]
fn separate_canonical_install_reopens() {
    run_separate(false);
}
#[test]
fn separate_replay_preserves_exact_lock_bytes() {
    run_separate(true);
}

#[test]
fn lock_case_aliases_and_malformed_locks_are_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let roots = TransactionRoots::new(&root, &root);
    std::fs::write(dir.path().join("NOKO-LOCK.JSON"), b"bad").unwrap();
    assert!(roots.require_selected().is_err());
    assert!(roots.read_leaf("noko-lock.json").is_err());
    std::fs::remove_file(dir.path().join("NOKO-LOCK.JSON")).unwrap();
    std::fs::write(dir.path().join("noko-lock.json"), b"bad").unwrap();
    assert!(roots.require_selected().is_err());
}

#[test]
fn separate_lock_rename_crash_recovers_forward() {
    use noko_fsafe::{FaultHooks, FaultPoint, FsafeError};
    use std::sync::Arc;
    struct FailAfterRename;
    impl FaultHooks for FailAfterRename {
        fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::AfterRename && path == "noko-lock.json" {
                return Err(FsafeError::FaultInjected(point, path.into()));
            }
            Ok(())
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let scope_path = dir.path().join("scope");
    let lock_path = dir.path().join("locks");
    std::fs::create_dir(&scope_path).unwrap();
    std::fs::create_dir(&lock_path).unwrap();
    std::fs::create_dir(scope_path.join("packages")).unwrap();
    let scope = Root::open(&scope_path.canonicalize().unwrap(), true, None).unwrap();
    let lock = Root::open(
        &lock_path.canonicalize().unwrap(),
        true,
        Some(Arc::new(FailAfterRename)),
    )
    .unwrap();
    let roots = TransactionRoots::new(&scope, &lock);
    let bytes = br#"{"lockfileVersion":1,"generatedBy":"noko","packages":{}}"#;
    let (mut record, allowed) = crate::pkgtxn::tests::fixture();
    record.phase = pkgtxn::Phase::Preparing;
    record.before_lock_digest = None;
    record.after_lock_digest = digest(bytes);
    record.lock_changed = true;
    record.lock_authority = Some(roots.authority().unwrap());
    record.targets[0].before_digest = None;
    let stage = format!("packages/.noko-pkg-stage-{}/foo", record.transaction_id);
    let stage_parent = scope_path.join(&stage).parent().unwrap().to_path_buf();
    std::fs::create_dir(&stage_parent).unwrap();
    std::fs::set_permissions(&stage_parent, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::create_dir(scope_path.join(&stage)).unwrap();
    std::fs::write(scope_path.join(&stage).join("data"), b"package").unwrap();
    record.targets[0].after_digest =
        crate::txn_target_digest::observe_target(&scope, &stage).unwrap();
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    assert!(execute_with_roots(&guard, &roots, &mut record, &allowed, bytes).is_err());
    assert!(scope_path.join("packages/.pkg-txn.json").exists());
    assert_eq!(
        std::fs::read(lock_path.join("noko-lock.json")).unwrap(),
        bytes
    );
    drop(guard);
    let lock = Root::open(&lock_path.canonicalize().unwrap(), true, None).unwrap();
    let roots = TransactionRoots::new(&scope, &lock);
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    recover_with_roots(&guard, &roots, &allowed).unwrap();
    assert!(!scope_path.join("packages/.pkg-txn.json").exists());
    assert_eq!(
        std::fs::read(scope_path.join("packages/foo/data")).unwrap(),
        b"package"
    );
}

#[test]
fn lock_permissions_distinguish_portable_and_private_artifacts() {
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
    let roots = TransactionRoots::new(&root, &root);
    let bytes = b"lock bytes";
    let portable = dir.path().join("noko-lock.json");
    std::fs::write(&portable, bytes).unwrap();
    std::fs::set_permissions(&portable, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        roots.read_leaf("noko-lock.json").unwrap().as_deref(),
        Some(bytes.as_slice())
    );
    std::fs::set_permissions(&portable, std::fs::Permissions::from_mode(0o664)).unwrap();
    assert!(roots.read_leaf("noko-lock.json").is_err());
    let private = dir.path().join(".noko-lock-stage-test.json");
    std::fs::write(&private, bytes).unwrap();
    std::fs::set_permissions(&private, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(roots.read_leaf(".noko-lock-stage-test.json").is_err());
    std::fs::set_permissions(&private, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        roots
            .read_leaf(".noko-lock-stage-test.json")
            .unwrap()
            .as_deref(),
        Some(bytes.as_slice())
    );
}
