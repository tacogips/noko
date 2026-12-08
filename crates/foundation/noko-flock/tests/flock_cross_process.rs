#![cfg(unix)]
use noko_flock::{FlockError, LockFile, LockKey, LockMode, LockRegistry};
use proptest::prelude::*;
use std::{
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[test]
fn child_lock() {
    let Ok(path) = std::env::var("NOKO_FLOCK_CHILD") else {
        return;
    };
    let lock = LockFile::open(path.as_ref()).unwrap();
    lock.lock(LockMode::Exclusive).unwrap();
    println!("LOCKED");
    std::io::stdout().flush().unwrap();
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
}
#[tokio::test]
async fn cross_process_exclusion() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lock");
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "child_lock", "--nocapture"])
        .env("NOKO_FLOCK_CHILD", &path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut out = BufReader::new(child.stdout.take().unwrap());
    loop {
        let mut line = String::new();
        assert!(out.read_line(&mut line).unwrap() > 0);
        if line.contains("LOCKED") {
            break;
        }
    }
    let lock = LockFile::open(&path).unwrap();
    assert!(!lock.try_lock(LockMode::Exclusive).unwrap());
    writeln!(child.stdin.take().unwrap(), "release").unwrap();
    assert!(child.wait().unwrap().success());
    lock.lock_async(
        LockMode::Exclusive,
        Duration::from_millis(1),
        CancellationToken::new(),
    )
    .await
    .unwrap();
}
#[test]
fn mode_matrix() {
    for (first, second, expected) in [
        (LockMode::Shared, LockMode::Shared, true),
        (LockMode::Shared, LockMode::Exclusive, false),
        (LockMode::Exclusive, LockMode::Shared, false),
        (LockMode::Exclusive, LockMode::Exclusive, false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("lock");
        let a = LockFile::open(&path).unwrap();
        let b = LockFile::open(&path).unwrap();
        assert!(a.try_lock(first).unwrap());
        assert_eq!(b.try_lock(second).unwrap(), expected);
    }
}
#[tokio::test]
async fn reentry_invalid_and_cancellation() {
    let dir = tempfile::tempdir().unwrap();
    let key = LockKey::new(dir.path().join("lock"));
    let reg = LockRegistry::new();
    let other = LockRegistry::new();
    let first = reg
        .try_acquire(key.clone(), LockMode::Shared, None)
        .unwrap()
        .unwrap();
    let token = first.token();
    assert!(matches!(
        other.try_acquire(key.clone(), LockMode::Shared, Some(&token)),
        Err(FlockError::InvalidHolder)
    ));
    let second = reg
        .try_acquire(key.clone(), LockMode::Shared, Some(&token))
        .unwrap()
        .unwrap();
    assert!(matches!(
        reg.try_acquire(key.clone(), LockMode::Exclusive, Some(&token)),
        Err(FlockError::ModeConflict)
    ));
    drop(first);
    let observer = LockFile::open(key.path()).unwrap();
    assert!(!observer.try_lock(LockMode::Exclusive).unwrap());
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        reg.acquire(key.clone(), LockMode::Exclusive, None, cancel)
            .await,
        Err(FlockError::Cancelled)
    ));
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        observer
            .lock_async(LockMode::Exclusive, Duration::from_millis(1), cancel)
            .await,
        Err(FlockError::Cancelled)
    ));
    drop(second);
    assert!(matches!(
        reg.try_acquire(key.clone(), LockMode::Shared, Some(&token)),
        Err(FlockError::InvalidHolder)
    ));
    assert!(observer.try_lock(LockMode::Exclusive).unwrap());
}
proptest! {
    #[test]
    fn randomized_guard_drops(order in prop::collection::vec(any::<usize>(), 1..60)) {
        let dir = tempfile::tempdir().unwrap(); let key = LockKey::new(dir.path().join("lock")); let reg = LockRegistry::new();
        let first = reg.try_acquire(key.clone(), LockMode::Exclusive, None).unwrap().unwrap(); let token = first.token();
        let mut guards = vec![first];
        for _ in &order { guards.push(reg.try_acquire(key.clone(), LockMode::Exclusive, Some(&token)).unwrap().unwrap()); }
        let observer = LockFile::open(key.path()).unwrap();
        for n in order { let index = n % guards.len(); guards.swap_remove(index); prop_assert!(!observer.try_lock(LockMode::Exclusive).unwrap()); }
        drop(guards); prop_assert!(observer.try_lock(LockMode::Exclusive).unwrap());
    }
}

#[test]
fn descriptor_leaks() {
    if std::env::var_os("NOKO_FLOCK_FD_CHILD").is_none() {
        let status = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "descriptor_leaks", "--nocapture"])
            .env("NOKO_FLOCK_FD_CHILD", "1")
            .status()
            .unwrap();
        assert!(status.success());
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let key = LockKey::new(dir.path().join("lock"));
    let count = || std::fs::read_dir("/dev/fd").unwrap().count();
    let before = count();
    for _ in 0..128 {
        let lock = LockFile::open(key.path()).unwrap();
        assert!(lock.try_lock(LockMode::Exclusive).unwrap());
        drop(lock);
        let registry = LockRegistry::new();
        let guard = registry
            .try_acquire(key.clone(), LockMode::Exclusive, None)
            .unwrap()
            .unwrap();
        drop(guard);
    }
    assert_eq!(count(), before);
}

proptest! {
    #[test]
    fn distinct_keys_are_isolated(operations in prop::collection::vec(any::<bool>(), 1..60)) {
        let dir = tempfile::tempdir().unwrap();
        let a = LockKey::new(dir.path().join("a"));
        let b = LockKey::new(dir.path().join("b"));
        let registry = LockRegistry::new();
        let keep = registry.try_acquire(b.clone(), LockMode::Exclusive, None).unwrap().unwrap();
        let observer = LockFile::open(b.path()).unwrap();
        for reenter in operations {
            let guard = registry.try_acquire(a.clone(), LockMode::Shared, None).unwrap().unwrap();
            let nested = if reenter { registry.try_acquire(a.clone(), LockMode::Shared, Some(&guard.token())).unwrap() } else { None };
            drop(guard); drop(nested);
            prop_assert!(!observer.try_lock(LockMode::Exclusive).unwrap());
        }
        drop(keep);
        prop_assert!(observer.try_lock(LockMode::Exclusive).unwrap());
    }
}

#[tokio::test]
async fn cancellation_while_waiting_releases_resources() {
    let dir = tempfile::tempdir().unwrap();
    let key = LockKey::new(dir.path().join("lock"));
    let owner = LockFile::open(key.path()).unwrap();
    owner.lock(LockMode::Exclusive).unwrap();
    let contender = LockFile::open(key.path()).unwrap();
    let cancel_file = CancellationToken::new();
    let waiting_file = contender.lock_async(
        LockMode::Exclusive,
        Duration::from_millis(1),
        cancel_file.clone(),
    );
    tokio::pin!(waiting_file);
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut waiting_file)
            .await
            .is_err()
    );
    cancel_file.cancel();
    assert!(matches!(waiting_file.await, Err(FlockError::Cancelled)));

    let registry = LockRegistry::new();
    let cancel_registry = CancellationToken::new();
    let waiting_registry = registry.acquire(
        key.clone(),
        LockMode::Exclusive,
        None,
        cancel_registry.clone(),
    );
    tokio::pin!(waiting_registry);
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut waiting_registry)
            .await
            .is_err()
    );
    cancel_registry.cancel();
    assert!(matches!(waiting_registry.await, Err(FlockError::Cancelled)));
    owner.unlock().unwrap();
    let acquired = registry
        .try_acquire(key, LockMode::Exclusive, None)
        .unwrap();
    assert!(acquired.is_some());
}
