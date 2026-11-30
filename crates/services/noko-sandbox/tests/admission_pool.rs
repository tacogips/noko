#![cfg(unix)]

use std::{
    env, fs,
    io::{Read, Write},
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
    process::{Child, Command, Stdio},
    time::Duration,
};

use noko_sandbox::{AdmissionError, AdmissionPool, EnvMap};
use noko_workflow::model::Admission;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

const HOLDER_DIRECTORY: &str = "NOKO_ADMISSION_TEST_HOLDER_DIRECTORY";
const WAIT: Duration = Duration::from_secs(2);

fn private_temp() -> tempfile::TempDir {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    temp
}

fn pool(path: &Path, capacity: u8) -> AdmissionPool {
    AdmissionPool::new(path, capacity, WAIT, Duration::ZERO).unwrap()
}

#[tokio::test]
async fn weighted_attempt_never_retains_a_partial_lease_and_capacity_is_shared() {
    let temp = private_temp();
    let path = temp.path().join("private/pool");
    let first = pool(&path, 3);
    let second = pool(&path, 3);
    let cancel = CancellationToken::new();
    let lease = first
        .acquire(2, Instant::now() + WAIT, &cancel)
        .await
        .unwrap();
    assert_eq!(lease.weight(), 2);
    let failure = second
        .acquire(2, Instant::now() + Duration::from_millis(45), &cancel)
        .await
        .err();
    assert_eq!(failure, Some(AdmissionError::TimedOut));
    let spare = second
        .acquire(1, Instant::now() + WAIT, &cancel)
        .await
        .unwrap();
    assert_eq!(spare.weight(), 1);
    assert!(matches!(
        pool(&path, 2)
            .acquire(1, Instant::now() + WAIT, &cancel)
            .await,
        Err(AdmissionError::Blocked(
            "configured capacity differs from the shared admission pool"
        ))
    ));
    assert_eq!(fs::read(path.join("capacity")).unwrap(), b"3\n");
    drop(lease);
    drop(spare);
    assert_eq!(
        second
            .acquire(3, Instant::now() + WAIT, &cancel)
            .await
            .unwrap()
            .weight(),
        3
    );
}

#[tokio::test]
async fn deadline_reserve_and_cancellation_release_the_pool() {
    let temp = private_temp();
    let config = Admission {
        directory_environment: "FIXTURE_DIR".to_owned(),
        capacity: 1,
        weight: 1,
        wait_timeout_seconds: 2,
        minimum_remaining_seconds: 1,
    };
    assert!(AdmissionPool::from_workflow(&config, &EnvMap::new()).is_err());
    let env = EnvMap::from([(
        "FIXTURE_DIR".to_owned(),
        temp.path().to_str().unwrap().to_owned(),
    )]);
    let (configured, weight) = AdmissionPool::from_workflow(&config, &env).unwrap();
    let cancel = CancellationToken::new();
    let deadline = Instant::now() + Duration::from_millis(200);
    assert_eq!(
        configured.acquire(weight, deadline, &cancel).await.err(),
        Some(AdmissionError::InsufficientTime)
    );
    assert!(!temp.path().join("admission.lock").exists());

    let lease = configured
        .acquire(weight, Instant::now() + WAIT, &cancel)
        .await
        .unwrap();
    let waiting = pool(temp.path(), 1);
    let waiter = waiting.acquire(1, Instant::now() + WAIT, &cancel);
    let trigger = async {
        tokio::time::sleep(Duration::from_millis(35)).await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(waiter, trigger);
    assert_eq!(result.err(), Some(AdmissionError::Cancelled));
    drop(lease);
    let fresh = CancellationToken::new();
    assert!(
        waiting
            .acquire(1, Instant::now() + WAIT, &fresh)
            .await
            .is_ok()
    );
}

#[tokio::test]
async fn verifies_lock_inode_types_and_repairs_only_an_interrupted_initial_capacity() {
    let temp = private_temp();
    let pool = pool(temp.path(), 3);
    let cancel = CancellationToken::new();
    let record = temp.path().join("capacity");
    fs::write(&record, b"2").unwrap();
    fs::set_permissions(&record, fs::Permissions::from_mode(0o600)).unwrap();
    let lease = pool
        .acquire(1, Instant::now() + WAIT, &cancel)
        .await
        .unwrap();
    drop(lease);
    assert_eq!(fs::read(&record).unwrap(), b"3\n");
    fs::write(&record, b"garbled\n").unwrap();
    assert!(matches!(
        pool.acquire(1, Instant::now() + WAIT, &cancel).await,
        Err(AdmissionError::Blocked(
            "invalid shared admission capacity record"
        ))
    ));
    fs::write(&record, b"3\n").unwrap();
    let guard = temp.path().join("admission.lock");
    fs::remove_file(&guard).unwrap();
    symlink(&record, &guard).unwrap();
    assert!(matches!(
        pool.acquire(1, Instant::now() + WAIT, &cancel).await,
        Err(AdmissionError::Blocked(_))
    ));
    assert_eq!(fs::read(&record).unwrap(), b"3\n");
}

struct TestChild(Child);

impl Drop for TestChild {
    fn drop(&mut self) {
        if self.0.try_wait().ok().flatten().is_none() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

#[tokio::test]
async fn independent_processes_share_capacity_and_release_on_child_exit() {
    let temp = private_temp();
    let child = Command::new(env::current_exe().unwrap())
        .arg("--exact")
        .arg("cross_process_lease_holder")
        .env_clear()
        .env(HOLDER_DIRECTORY, temp.path())
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    let mut child = TestChild(child);
    let deadline = Instant::now() + WAIT;
    while !temp.path().join("holder.ready").is_file() {
        assert!(
            Instant::now() < deadline,
            "local holder failed to acquire slots"
        );
        assert!(child.0.try_wait().unwrap().is_none(), "local holder exited");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    let parent = pool(temp.path(), 3);
    let cancel = CancellationToken::new();
    assert_eq!(
        parent
            .acquire(2, Instant::now() + Duration::from_millis(40), &cancel)
            .await
            .err(),
        Some(AdmissionError::TimedOut),
    );
    let spare = parent
        .acquire(1, Instant::now() + WAIT, &cancel)
        .await
        .unwrap();
    assert_eq!(spare.weight(), 1);
    child.0.stdin.take().unwrap().write_all(b"x").unwrap();
    assert!(child.0.wait().unwrap().success());
    drop(spare);
    assert_eq!(
        parent
            .acquire(3, Instant::now() + WAIT, &cancel)
            .await
            .unwrap()
            .weight(),
        3
    );
}

#[tokio::test]
async fn cross_process_lease_holder() {
    let Some(directory) = env::var_os(HOLDER_DIRECTORY) else {
        return;
    };
    let directory = std::path::PathBuf::from(directory);
    let child = pool(&directory, 3);
    let lease = child
        .acquire(2, Instant::now() + WAIT, &CancellationToken::new())
        .await
        .unwrap();
    fs::write(directory.join("holder.ready"), b"ready").unwrap();
    std::io::stdin().read_exact(&mut [0]).unwrap();
    assert_eq!(lease.weight(), 2);
}
