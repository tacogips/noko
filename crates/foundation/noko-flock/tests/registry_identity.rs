#![cfg(unix)]
use noko_flock::{FlockError, LockFile, LockKey, LockMode, LockRegistry};
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;

/// A lock file reachable both directly and through a symlinked parent.
fn aliased() -> (tempfile::TempDir, LockKey, LockKey) {
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("real");
    std::fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, dir.path().join("alias")).unwrap();
    let direct = LockKey::new(real.join("lock"));
    let alias = LockKey::new(dir.path().join("alias/lock"));
    (dir, direct, alias)
}

fn exclusive_is_free(path: &Path) -> bool {
    LockFile::open(path)
        .unwrap()
        .try_lock(LockMode::Exclusive)
        .unwrap()
}

#[tokio::test]
async fn holder_reenters_through_a_path_alias() {
    let (_dir, direct, alias) = aliased();
    let registry = LockRegistry::new();
    let first = registry
        .try_acquire(direct.clone(), LockMode::Exclusive, None)
        .unwrap()
        .unwrap();
    let second = tokio::time::timeout(
        Duration::from_secs(5),
        registry.acquire(
            alias.clone(),
            LockMode::Exclusive,
            Some(&first.token()),
            CancellationToken::new(),
        ),
    )
    .await
    .expect("alias re-entry must not wait")
    .unwrap();
    assert_eq!(second.key(), &alias);
    drop(first);
    assert!(!exclusive_is_free(direct.path()));
    drop(second);
    assert!(exclusive_is_free(direct.path()));
}

#[test]
fn shared_aliases_join_one_entry_and_exclusive_aliases_contend() {
    let (_dir, direct, alias) = aliased();
    let registry = LockRegistry::new();
    let first = registry
        .try_acquire(direct.clone(), LockMode::Shared, None)
        .unwrap()
        .unwrap();
    let second = registry
        .try_acquire(alias.clone(), LockMode::Shared, None)
        .unwrap()
        .unwrap();
    // The joined holder shares the entry, so its token re-enters through either name.
    let third = registry
        .try_acquire(direct.clone(), LockMode::Shared, Some(&second.token()))
        .unwrap()
        .unwrap();
    assert!(
        registry
            .try_acquire(alias.clone(), LockMode::Exclusive, None)
            .unwrap()
            .is_none()
    );
    drop(first);
    drop(third);
    // Neither the rejected request nor the earlier releases dropped the OS lock.
    assert!(!exclusive_is_free(alias.path()));
    drop(second);
    assert!(exclusive_is_free(alias.path()));
}

#[tokio::test]
async fn conflicting_mode_reentry_fails_immediately() {
    for (held, wanted) in [
        (LockMode::Shared, LockMode::Exclusive),
        (LockMode::Exclusive, LockMode::Shared),
    ] {
        let (_dir, direct, alias) = aliased();
        let registry = LockRegistry::new();
        let guard = registry
            .try_acquire(direct.clone(), held, None)
            .unwrap()
            .unwrap();
        for key in [direct.clone(), alias] {
            assert!(matches!(
                registry.try_acquire(key.clone(), wanted, Some(&guard.token())),
                Err(FlockError::ModeConflict)
            ));
            let result = tokio::time::timeout(
                Duration::from_secs(5),
                registry.acquire(key, wanted, Some(&guard.token()), CancellationToken::new()),
            )
            .await
            .expect("conflicting re-entry must not wait");
            assert!(matches!(result, Err(FlockError::ModeConflict)));
        }
        // The failed attempts did not change the holder's depth.
        drop(guard);
        assert!(exclusive_is_free(direct.path()));
    }
}

#[test]
fn token_is_rejected_for_another_or_replaced_file() {
    let (dir, direct, _alias) = aliased();
    let registry = LockRegistry::new();
    let guard = registry
        .try_acquire(direct.clone(), LockMode::Exclusive, None)
        .unwrap()
        .unwrap();
    let other = LockKey::new(dir.path().join("other"));
    assert!(matches!(
        registry.try_acquire(other.clone(), LockMode::Exclusive, Some(&guard.token())),
        Err(FlockError::InvalidHolder)
    ));
    assert!(!other.path().exists(), "validation must not create files");
    std::fs::remove_file(direct.path()).unwrap();
    std::fs::write(direct.path(), b"").unwrap();
    assert!(matches!(
        registry.try_acquire(direct, LockMode::Exclusive, Some(&guard.token())),
        Err(FlockError::InvalidHolder)
    ));
}
