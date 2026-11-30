#![cfg(unix)]
use noko_fsafe::Root;
use noko_pkg::store_lock::StoreGuard;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::mpsc,
    time::Duration,
};

fn root(path: &std::path::Path) -> Root {
    Root::open(&path.canonicalize().unwrap(), true, None).unwrap()
}

#[test]
fn missing_and_unsafe_locks_fail_closed() {
    let dir = tempfile::tempdir().unwrap();
    assert!(StoreGuard::shared(root(dir.path())).is_err());
    assert!(StoreGuard::exclusive_existing(root(dir.path())).is_err());
    assert!(!dir.path().join(".packages.lock").exists());
    symlink("missing", dir.path().join(".packages.lock")).unwrap();
    assert!(StoreGuard::shared(root(dir.path())).is_err());
    assert!(StoreGuard::exclusive_existing(root(dir.path())).is_err());
    assert!(StoreGuard::exclusive(root(dir.path())).is_err());
}

#[test]
fn read_only_lock_holds_writer_until_callback_finishes() {
    let dir = tempfile::tempdir().unwrap();
    drop(StoreGuard::exclusive(root(dir.path())).unwrap());
    let lock_path = dir.path().join(".packages.lock");
    fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o400)).unwrap();
    let guard = StoreGuard::shared(root(dir.path())).unwrap();
    let (started_tx, started_rx) = mpsc::channel();
    let (done_tx, done_rx) = mpsc::channel();
    let path = dir.path().to_path_buf();
    let writer = std::thread::spawn(move || {
        started_tx.send(()).unwrap();
        let _guard = StoreGuard::exclusive_existing(root(&path)).unwrap();
        done_tx.send(()).unwrap();
    });
    started_rx.recv().unwrap();
    guard.with_locked(|_| assert!(done_rx.recv_timeout(Duration::from_millis(100)).is_err()));
    drop(guard);
    done_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    writer.join().unwrap();
    assert_eq!(
        fs::metadata(&lock_path).unwrap().permissions().mode() & 0o777,
        0o400
    );
    assert!(fs::read(lock_path).unwrap().is_empty());
}

#[test]
fn existing_exclusive_preserves_identity_and_bytes_across_modes() {
    let dir = tempfile::tempdir().unwrap();
    let lock_path = dir.path().join(".packages.lock");
    let original = StoreGuard::exclusive(root(dir.path()))
        .unwrap()
        .lock_identity();
    fs::write(&lock_path, b"persistent lock fixture").unwrap();

    let shared = StoreGuard::shared(root(dir.path())).unwrap();
    assert_eq!(shared.lock_identity(), original);
    drop(shared);
    let exclusive = StoreGuard::exclusive_existing(root(dir.path())).unwrap();
    exclusive.require_exclusive().unwrap();
    assert_eq!(exclusive.lock_identity(), original);
    assert_eq!(fs::read(&lock_path).unwrap(), b"persistent lock fixture");
    drop(exclusive);
    assert_eq!(
        StoreGuard::shared(root(dir.path()))
            .unwrap()
            .lock_identity(),
        original
    );
}

#[test]
fn existing_exclusive_never_recreates_a_missing_upgrade_inode() {
    let dir = tempfile::tempdir().unwrap();
    let lock_path = dir.path().join(".packages.lock");
    let moved = dir.path().join("old-lock");
    let old_identity = StoreGuard::exclusive(root(dir.path()))
        .unwrap()
        .lock_identity();
    let shared = StoreGuard::shared(root(dir.path())).unwrap();
    assert_eq!(shared.lock_identity(), old_identity);
    drop(shared);

    fs::rename(&lock_path, &moved).unwrap();
    assert!(StoreGuard::exclusive_existing(root(dir.path())).is_err());
    assert!(!lock_path.exists());
    assert!(moved.is_file());

    let replacement = StoreGuard::exclusive(root(dir.path()))
        .unwrap()
        .lock_identity();
    assert_ne!(replacement, old_identity);
    let exclusive = StoreGuard::exclusive_existing(root(dir.path())).unwrap();
    assert_eq!(exclusive.lock_identity(), replacement);
}

#[test]
fn lock_modes_do_not_adopt_a_noncanonical_case_alias() {
    let dir = tempfile::tempdir().unwrap();
    let alias = dir.path().join(".PACKAGES.LOCK");
    let lock_path = dir.path().join(".packages.lock");
    fs::write(&alias, b"unrelated file").unwrap();
    let aliases_resolve = lock_path.exists();
    assert!(StoreGuard::shared(root(dir.path())).is_err());
    assert!(StoreGuard::exclusive_existing(root(dir.path())).is_err());

    if aliases_resolve {
        assert!(StoreGuard::exclusive(root(dir.path())).is_err());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    } else {
        StoreGuard::exclusive(root(dir.path()))
            .unwrap()
            .require_current_lock()
            .unwrap();
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 2);
    }
    assert_eq!(fs::read(&alias).unwrap(), b"unrelated file");
}

#[test]
fn current_lock_rejects_exact_spelling_loss_even_if_the_inode_still_resolves() {
    let dir = tempfile::tempdir().unwrap();
    let lock_path = dir.path().join(".packages.lock");
    let intermediate = dir.path().join("intermediate");
    let guard = StoreGuard::exclusive(root(dir.path())).unwrap();
    fs::rename(&lock_path, &intermediate).unwrap();
    fs::rename(&intermediate, dir.path().join(".PACKAGES.LOCK")).unwrap();
    assert!(guard.require_current_lock().is_err());
}
