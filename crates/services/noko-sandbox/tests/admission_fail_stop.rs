#![cfg(unix)]

use std::{os::unix::fs::PermissionsExt, path::Path, time::Duration};

use noko_procrun::ShutdownProof;
use noko_sandbox::{AdmissionError, AdmissionPool};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn unverified_shutdown_fences_other_pool_after_lease_drop() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let first = AdmissionPool::new(temp.path(), 1, Duration::from_secs(2), Duration::ZERO).unwrap();
    let second =
        AdmissionPool::new(temp.path(), 1, Duration::from_secs(2), Duration::ZERO).unwrap();
    let cancel = CancellationToken::new();
    let mut lease = first
        .acquire(1, Instant::now() + Duration::from_secs(2), &cancel)
        .await
        .unwrap();
    lease.arm_fail_stop().unwrap();
    assert!(lease.confirm_stopped(ShutdownProof::Unverified).is_err());
    drop(lease);
    assert_eq!(
        second
            .acquire(1, Instant::now() + Duration::from_secs(2), &cancel)
            .await
            .err(),
        Some(AdmissionError::Blocked(
            "admission slot requires shutdown recovery"
        ))
    );
}

#[tokio::test]
async fn confirmed_shutdown_releases_armed_slots() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let pool = AdmissionPool::new(temp.path(), 2, Duration::from_secs(2), Duration::ZERO).unwrap();
    let cancel = CancellationToken::new();
    let mut lease = pool
        .acquire(2, Instant::now() + Duration::from_secs(2), &cancel)
        .await
        .unwrap();
    lease.arm_fail_stop().unwrap();
    lease
        .confirm_stopped(ShutdownProof::ConfirmedStopped)
        .unwrap();
    drop(lease);
    assert!(
        pool.acquire(2, Instant::now() + Duration::from_secs(2), &cancel)
            .await
            .is_ok()
    );
}

#[tokio::test]
async fn child_arms_fail_stop_slot() {
    let Some(path) = std::env::var_os("NOKO_TEST_FAIL_STOP_POOL") else {
        return;
    };
    let pool =
        AdmissionPool::new(Path::new(&path), 1, Duration::from_secs(2), Duration::ZERO).unwrap();
    let mut lease = pool
        .acquire(
            1,
            Instant::now() + Duration::from_secs(2),
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    lease.arm_fail_stop().unwrap();
}

#[tokio::test]
async fn fail_stop_survives_process_exit_and_pool_reopen() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let exit = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("child_arms_fail_stop_slot")
        .env_clear()
        .env("NOKO_TEST_FAIL_STOP_POOL", temp.path())
        .status()
        .unwrap();
    assert!(exit.success());
    let pool = AdmissionPool::new(temp.path(), 1, Duration::from_secs(2), Duration::ZERO).unwrap();
    assert_eq!(
        pool.acquire(
            1,
            Instant::now() + Duration::from_secs(2),
            &CancellationToken::new()
        )
        .await
        .err(),
        Some(AdmissionError::Blocked(
            "admission slot requires shutdown recovery"
        ))
    );
}

#[tokio::test]
async fn quarantined_slots_are_bounded_and_healthy_slots_reopen() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let pool = || {
        AdmissionPool::new(temp.path(), 8, Duration::from_secs(1), Duration::ZERO)
            .unwrap()
            .with_fenced_slot_quarantine()
    };
    let cancel = CancellationToken::new();
    let deadline = || Instant::now() + Duration::from_secs(2);
    let first = pool();
    let mut orphan = first.acquire(1, deadline(), &cancel).await.unwrap();
    orphan.arm_fail_stop().unwrap();
    drop(orphan);
    let second = pool();
    let mut leases = Vec::new();
    for _ in 0..7 {
        let mut lease = second.acquire(1, deadline(), &cancel).await.unwrap();
        lease.arm_fail_stop().unwrap();
        leases.push(lease);
    }
    assert!(matches!(
        first.acquire(1, deadline(), &cancel).await,
        Err(AdmissionError::TimedOut)
    ));
    let mut clean = leases.pop().unwrap();
    clean
        .confirm_stopped(ShutdownProof::ConfirmedStopped)
        .unwrap();
    drop(clean);
    let reopened = pool();
    assert!(reopened.acquire(1, deadline(), &cancel).await.is_ok());
}
