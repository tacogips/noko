#![cfg(unix)]
use noko_google_auth::storage::FsafePrivateStorage;
use std::{os::unix::fs::PermissionsExt, time::Duration};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn distinct_profiles_do_not_serialize() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let base = std::fs::canonicalize(tmp.path()).unwrap();
    let storage = FsafePrivateStorage::default();
    let first_path = base.join("first");
    let second_path = base.join("second");
    let first = storage
        .lock_refresh(&first_path, CancellationToken::new())
        .await
        .unwrap();
    let second = tokio::time::timeout(
        Duration::from_secs(1),
        storage.lock_refresh(&second_path, CancellationToken::new()),
    )
    .await
    .unwrap()
    .unwrap();
    drop((first, second));
}

#[derive(Default)]
struct RaceState {
    arrivals: usize,
    staged: Vec<(u64, u64)>,
}

struct PublishBarrier {
    dir: std::path::PathBuf,
    state: std::sync::Mutex<RaceState>,
    wake: std::sync::Condvar,
}

impl noko_google_auth::storage::StorageHooks for PublishBarrier {
    fn before_lock_publish(&self) -> std::io::Result<()> {
        use std::os::unix::fs::MetadataExt;
        let mut state = self.state.lock().unwrap();
        state.arrivals += 1;
        if state.arrivals == 2 {
            assert!(!self.dir.join("token.lock").exists());
            for entry in std::fs::read_dir(&self.dir)? {
                let entry = entry?;
                if entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".noko-lock-")
                {
                    let meta = entry.metadata()?;
                    assert_eq!(meta.mode() & 0o777, 0o600);
                    state.staged.push((meta.dev(), meta.ino()));
                }
            }
            assert_eq!(state.staged.len(), 2);
            assert_ne!(state.staged[0], state.staged[1]);
            self.wake.notify_all();
        } else {
            let (result, timeout) = self
                .wake
                .wait_timeout_while(state, Duration::from_secs(5), |state| state.arrivals < 2)
                .unwrap();
            state = result;
            if timeout.timed_out() && state.arrivals < 2 {
                return Err(std::io::Error::other(
                    "second staged contender did not arrive",
                ));
            }
        }
        Ok(())
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn concurrent_staged_lock_publication_converges_and_refreshes_once() {
    use noko_google_auth::storage::{FsafeAclProbe, PrivateStorage};
    use std::os::unix::fs::MetadataExt;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    let tmp = tempfile::tempdir().unwrap();
    std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = std::fs::canonicalize(tmp.path()).unwrap();
    let path = dir.join("token");
    FsafePrivateStorage::default().write(&path, b"0").unwrap();
    let barrier = Arc::new(PublishBarrier {
        dir: dir.clone(),
        state: std::sync::Mutex::new(RaceState::default()),
        wake: std::sync::Condvar::new(),
    });
    let refresh_count = Arc::new(AtomicUsize::new(0));
    let mut tasks = Vec::new();
    for _ in 0..2 {
        let storage = FsafePrivateStorage::with_hooks(Arc::new(FsafeAclProbe), barrier.clone());
        let path = path.clone();
        let calls = refresh_count.clone();
        tasks.push(tokio::spawn(async move {
            storage
                .refresh_if_due(
                    &path,
                    1,
                    |bytes| {
                        std::str::from_utf8(bytes)
                            .unwrap()
                            .parse::<u64>()
                            .map_err(|e| {
                                noko_google_auth::storage::StorageError::Io(std::io::Error::other(
                                    e,
                                ))
                            })
                    },
                    move |_| async move {
                        calls.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        Ok(b"1000".to_vec())
                    },
                    CancellationToken::new(),
                )
                .await
        }));
    }
    for task in tasks {
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(10), task)
                .await
                .unwrap()
                .unwrap()
                .unwrap(),
            b"1000"
        );
    }
    assert_eq!(refresh_count.load(Ordering::SeqCst), 1);
    let state = barrier.state.lock().unwrap();
    assert_eq!(state.arrivals, 2);
    let lock = std::fs::metadata(dir.join("token.lock")).unwrap();
    assert_eq!(lock.mode() & 0o777, 0o600);
    assert!(state.staged.contains(&(lock.dev(), lock.ino())));
    assert!(std::fs::read_dir(&dir).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".noko-lock-")
    }));
}
