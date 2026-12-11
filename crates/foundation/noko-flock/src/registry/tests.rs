use super::*;

fn entries(registry: &LockRegistry) -> usize {
    registry.inner.state.lock().unwrap().entries.len()
}

fn exclusive_is_free(path: &Path) -> bool {
    LockFile::open(path)
        .unwrap()
        .try_lock(LockMode::Exclusive)
        .unwrap()
}

#[test]
fn replacement_after_flock_is_detected_and_the_new_file_is_locked() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lock");
    let moved = dir.path().join("moved");
    let registry = LockRegistry::new();
    let mut locks_taken = 0;
    let guard = registry
        .try_acquire_observed(LockKey::new(&path), LockMode::Exclusive, None, || {
            locks_taken += 1;
            if locks_taken == 1 {
                std::fs::rename(&path, &moved).unwrap();
                std::fs::write(&path, b"").unwrap();
            }
        })
        .unwrap()
        .unwrap();
    assert_eq!(locks_taken, 2);
    // The stale inode was released and the file now at the path is the one held.
    assert!(exclusive_is_free(&moved));
    assert!(!exclusive_is_free(&path));
    drop(guard);
    assert!(exclusive_is_free(&path));
    assert_eq!(entries(&registry), 0);
}

#[test]
fn unlink_after_flock_recreates_the_lock_file() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lock");
    let registry = LockRegistry::new();
    let mut locks_taken = 0;
    let guard = registry
        .try_acquire_observed(LockKey::new(&path), LockMode::Exclusive, None, || {
            locks_taken += 1;
            if locks_taken == 1 {
                std::fs::remove_file(&path).unwrap();
            }
        })
        .unwrap()
        .unwrap();
    assert_eq!(locks_taken, 2);
    assert!(!exclusive_is_free(&path));
    drop(guard);
}

#[test]
fn endless_replacement_is_bounded_and_leaks_no_entry() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lock");
    let registry = LockRegistry::new();
    let mut locks_taken = 0;
    let result = registry
        .try_acquire_observed(LockKey::new(&path), LockMode::Exclusive, None, || {
            locks_taken += 1;
            std::fs::remove_file(&path).unwrap();
        })
        .unwrap();
    assert!(result.is_none());
    assert_eq!(locks_taken, REPLACEMENT_ATTEMPTS);
    assert_eq!(entries(&registry), 0);
}

#[test]
fn concurrent_aliased_acquisition_is_exclusive_and_cleans_up() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("real");
    std::fs::create_dir(&real).unwrap();
    std::os::unix::fs::symlink(&real, dir.path().join("alias")).unwrap();
    let paths = [real.join("lock"), dir.path().join("alias/lock")];
    let registry = LockRegistry::new();
    let active = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for worker in 0..8 {
            let (registry, active, paths) = (&registry, &active, &paths);
            scope.spawn(move || {
                for round in 0..50 {
                    let key = LockKey::new(&paths[(worker + round) % 2]);
                    let guard = loop {
                        let attempt = registry
                            .try_acquire(key.clone(), LockMode::Exclusive, None)
                            .unwrap();
                        if let Some(guard) = attempt {
                            break guard;
                        }
                        std::thread::yield_now();
                    };
                    assert_eq!(active.fetch_add(1, Ordering::SeqCst), 0);
                    active.fetch_sub(1, Ordering::SeqCst);
                    drop(guard);
                }
            });
        }
    });
    assert_eq!(entries(&registry), 0);
    assert!(exclusive_is_free(&paths[0]));
}
