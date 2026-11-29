use std::{process::Command, time::Duration};

use noko_distributed::store::{SnapshotStore, StoreLock};
use noko_flock::LockRegistry;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn lock_contender_child() {
    let Ok(directory) = std::env::var("NOKO_LOCK_CONTENTION_DIR") else {
        return;
    };
    let dir = std::path::Path::new(&directory);
    let path = dir.join("snapshot.json");
    let lock = StoreLock::new(&path, LockRegistry::new());
    std::fs::write(dir.join("attempting"), b"ready").unwrap();
    let _guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
    std::fs::write(dir.join("acquired"), b"yes").unwrap();
    let store = SnapshotStore::open(&path).unwrap();
    let value: u64 = store.load().unwrap();
    store.save(&(value + 1)).unwrap();
}

#[tokio::test]
async fn separate_process_waits_for_lock_and_preserves_both_updates() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let path = dir.join("snapshot.json");
    let store = SnapshotStore::open(&path).unwrap();
    store.save(&0_u64).unwrap();
    let lock = StoreLock::new(&path, LockRegistry::new());
    let guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "lock_contender_child", "--nocapture"])
        .env("NOKO_LOCK_CONTENTION_DIR", &dir)
        .spawn()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while !dir.join("attempting").exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(!dir.join("acquired").exists());
    store.save(&1_u64).unwrap();
    drop(guard);
    assert!(child.wait().unwrap().success());
    assert_eq!(store.load::<u64>().unwrap(), 2);
}

#[test]
fn abandoned_temporary_file_does_not_damage_committed_snapshot() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap();
    let path = dir.join("snapshot.json");
    let store = SnapshotStore::open(&path).unwrap();
    store.save(&1_u64).unwrap();
    std::fs::write(dir.join(".snapshot.json.interrupted"), b"incomplete").unwrap();
    assert_eq!(store.load::<u64>().unwrap(), 1);
    store.save(&2_u64).unwrap();
    assert_eq!(store.load::<u64>().unwrap(), 2);
}
