use noko_app_core::supervisor::{BoxFuture, RestartPolicy, Supervisor};
use noko_redact::Redactor;
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};

type Factory = Arc<dyn Fn() -> BoxFuture<Result<(), String>> + Send + Sync>;

fn counting(counter: Arc<AtomicUsize>, fail: bool) -> Factory {
    Arc::new(move || {
        counter.fetch_add(1, Ordering::SeqCst);
        Box::pin(async move { if fail { Err("failure".into()) } else { Ok(()) } })
    })
}

async fn wait_for(counter: &AtomicUsize, expected: usize) {
    tokio::time::timeout(Duration::from_secs(4), async {
        while counter.load(Ordering::SeqCst) < expected {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn restart_never_runs_once() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn("never", RestartPolicy::Never, counting(count.clone(), true));
    wait_for(&count, 1).await;
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(count.load(Ordering::SeqCst), 1);
    supervisor.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn restart_on_failure_restarts_only_on_err() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let failed = Arc::new(AtomicUsize::new(0));
    let success = Arc::new(AtomicUsize::new(0));
    supervisor.spawn(
        "failed",
        RestartPolicy::OnFailure,
        counting(failed.clone(), true),
    );
    supervisor.spawn(
        "success",
        RestartPolicy::OnFailure,
        counting(success.clone(), false),
    );
    wait_for(&failed, 2).await;
    assert_eq!(success.load(Ordering::SeqCst), 1);
    supervisor.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn restart_always_restarts() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn(
        "always",
        RestartPolicy::Always,
        counting(count.clone(), false),
    );
    wait_for(&count, 2).await;
    supervisor.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn cancellation_does_not_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn(
        "cancel",
        RestartPolicy::Always,
        counting(count.clone(), true),
    );
    wait_for(&count, 1).await;
    supervisor.shutdown(Duration::from_millis(100)).await;
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn disable_stops_and_blocks_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let started = count.clone();
    let stopped = Arc::new(AtomicBool::new(false));
    let stopped_in_factory = stopped.clone();
    struct StopGuard(Arc<AtomicBool>);
    impl Drop for StopGuard {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }
    supervisor.spawn(
        "disable",
        RestartPolicy::Always,
        Arc::new(move || {
            let stopped = stopped_in_factory.clone();
            let started = started.clone();
            Box::pin(async move {
                let _guard = StopGuard(stopped);
                started.fetch_add(1, Ordering::SeqCst);
                std::future::pending().await
            })
        }),
    );
    wait_for(&count, 1).await;
    supervisor.disable("disable");
    supervisor.spawn(
        "disable",
        RestartPolicy::Always,
        counting(count.clone(), true),
    );
    tokio::time::timeout(Duration::from_secs(1), async {
        while !stopped.load(Ordering::SeqCst) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
    supervisor.shutdown(Duration::from_secs(1)).await;
    let log = std::fs::read_to_string(tmp.path().join("logs/supervisor.jsonl")).unwrap();
    assert!(log.contains("\"disabled\""));
    assert!(log.contains("\"exited\""));
    assert!(!log.contains("\"restarted\""));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn shutdown_is_bounded() {
    let tmp = tempfile::tempdir().unwrap();
    let mut supervisor = Supervisor::new(
        tmp.path().canonicalize().unwrap().join("logs"),
        Redactor::new(),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    struct SlowDrop;
    impl Drop for SlowDrop {
        fn drop(&mut self) {
            std::thread::sleep(Duration::from_millis(200));
        }
    }
    let started = count.clone();
    supervisor.spawn(
        "pending",
        RestartPolicy::Always,
        Arc::new(move || {
            started.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {
                let _guard = SlowDrop;
                std::future::pending::<()>().await;
                Ok(())
            })
        }),
    );
    wait_for(&count, 1).await;
    tokio::time::sleep(Duration::from_millis(20)).await;
    let start = std::time::Instant::now();
    tokio::time::timeout(
        Duration::from_secs(1),
        supervisor.shutdown(Duration::from_millis(50)),
    )
    .await
    .unwrap();
    assert!(start.elapsed() >= Duration::from_millis(50));
    assert!(start.elapsed() < Duration::from_millis(200));
    let log = std::fs::read_to_string(tmp.path().join("logs/supervisor.jsonl")).unwrap();
    assert!(log.contains("\"aborted\""));
}

#[tokio::test]
async fn jsonl_log_redacts_secrets() {
    let tmp = tempfile::tempdir().unwrap();
    let mut redactor = Redactor::new();
    redactor.register_secret("synthetic-secret");
    redactor.register_secret("boundary-secret-value");
    let mut supervisor =
        Supervisor::new(tmp.path().canonicalize().unwrap().join("logs"), redactor).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn(
        &format!("{}boundary-secret-value", "x".repeat(4090)),
        RestartPolicy::Never,
        counting(count.clone(), true),
    );
    wait_for(&count, 1).await;
    supervisor.shutdown(Duration::from_secs(1)).await;
    let log = std::fs::read_to_string(tmp.path().join("logs/supervisor.jsonl")).unwrap();
    assert!(!log.contains("boundary-secret-value"));
    assert!(!log.contains("boundary"));
    assert!(log.contains("[REDA"));
    for line in log.lines() {
        let _: serde_json::Value = serde_json::from_str(line).unwrap();
    }
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(
        std::fs::metadata(tmp.path().join("logs/supervisor.jsonl"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_writers_and_rotation() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut first = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let mut second = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    for i in 0..100 {
        first.spawn(
            &format!("first-{i}"),
            RestartPolicy::Never,
            counting(count.clone(), false),
        );
        second.spawn(
            &format!("second-{i}"),
            RestartPolicy::Never,
            counting(count.clone(), false),
        );
    }
    wait_for(&count, 200).await;
    tokio::time::timeout(Duration::from_secs(4), async {
        loop {
            let log = std::fs::read_to_string(dir.join("supervisor.jsonl")).unwrap_or_default();
            if log.lines().count() == 400 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap_or_else(|err| {
        panic!(
            "{err}; first failures={}, second failures={}, lines={}",
            first.log_failures(),
            second.log_failures(),
            std::fs::read_to_string(dir.join("supervisor.jsonl"))
                .unwrap_or_default()
                .lines()
                .count()
        )
    });
    first.shutdown(Duration::from_secs(2)).await;
    second.shutdown(Duration::from_secs(2)).await;
    assert_eq!(first.log_failures() + second.log_failures(), 0);
    let log = std::fs::read_to_string(dir.join("supervisor.jsonl")).unwrap();
    assert_eq!(log.lines().count(), 400);
    std::fs::write(
        dir.join("supervisor.jsonl"),
        vec![b'x'; 16 * 1024 * 1024 + 1],
    )
    .unwrap();
    let mut third = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    third.spawn(
        "rotation",
        RestartPolicy::Never,
        counting(count.clone(), false),
    );
    wait_for(&count, 1).await;
    third.shutdown(Duration::from_secs(1)).await;
    assert_eq!(
        std::fs::read(dir.join("supervisor.jsonl.1")).unwrap(),
        vec![b'x'; 16 * 1024 * 1024 + 1]
    );
    assert!(
        std::fs::metadata(dir.join("supervisor.jsonl"))
            .unwrap()
            .len()
            < 16 * 1024 * 1024
    );
    assert!(
        std::fs::read_to_string(dir.join("supervisor.jsonl"))
            .unwrap()
            .contains("rotation")
    );
    assert_eq!(third.log_failures(), 0);
}

#[tokio::test]
async fn panic_restarts_as_failure() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut supervisor = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let started = count.clone();
    supervisor.spawn(
        "panic",
        RestartPolicy::OnFailure,
        Arc::new(move || {
            started.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { panic!("synthetic panic") })
        }),
    );
    wait_for(&count, 2).await;
    supervisor.shutdown(Duration::from_secs(1)).await;
    let log = std::fs::read_to_string(dir.join("supervisor.jsonl")).unwrap();
    assert!(log.contains("factory panicked"));
    assert!(log.contains("restarted"));
}

#[tokio::test]
async fn oversized_event_is_bounded() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut supervisor = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let name = "é".repeat(9 * 1024 * 1024);
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn(&name, RestartPolicy::Never, counting(count.clone(), false));
    wait_for(&count, 1).await;
    supervisor.shutdown(Duration::from_secs(1)).await;
    let log = std::fs::read(dir.join("supervisor.jsonl")).unwrap();
    assert!(log.len() < 64 * 1024);
    assert_eq!(supervisor.log_failures(), 0);
    for line in log
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
    {
        let _: serde_json::Value = serde_json::from_slice(line).unwrap();
    }
}

#[tokio::test]
async fn insecure_log_is_quarantined() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut supervisor = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    std::fs::write(dir.join("supervisor.jsonl"), "old").unwrap();
    std::fs::set_permissions(
        dir.join("supervisor.jsonl"),
        std::fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn("safe", RestartPolicy::Never, counting(count.clone(), false));
    wait_for(&count, 1).await;
    supervisor.shutdown(Duration::from_secs(1)).await;
    assert_eq!(
        std::fs::read_to_string(dir.join("supervisor.jsonl.1")).unwrap(),
        "old"
    );
    assert_eq!(
        std::fs::metadata(dir.join("supervisor.jsonl"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    assert_eq!(supervisor.log_failures(), 0);
}

#[tokio::test]
async fn symlink_log_is_rejected() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut supervisor = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let outside = tmp.path().join("outside");
    std::fs::write(&outside, "untouched").unwrap();
    symlink(&outside, dir.join("supervisor.jsonl")).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    supervisor.spawn("safe", RestartPolicy::Never, counting(count.clone(), false));
    wait_for(&count, 1).await;
    supervisor.shutdown(Duration::from_secs(1)).await;
    assert_eq!(std::fs::read_to_string(outside).unwrap(), "untouched");
    assert!(supervisor.log_failures() > 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn lock_contention_does_not_block_disable_or_shutdown() {
    struct StopGuard(Arc<AtomicBool>);
    impl Drop for StopGuard {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap().join("logs");
    let mut supervisor = Supervisor::new(dir.clone(), Redactor::new()).unwrap();
    let started = Arc::new(AtomicUsize::new(0));
    let stopped = Arc::new(AtomicBool::new(false));
    let factory_started = started.clone();
    let factory_stopped = stopped.clone();
    supervisor.spawn(
        "blocked",
        RestartPolicy::Always,
        Arc::new(move || {
            let started = factory_started.clone();
            let stopped = factory_stopped.clone();
            Box::pin(async move {
                let _guard = StopGuard(stopped);
                started.fetch_add(1, Ordering::SeqCst);
                std::future::pending().await
            })
        }),
    );
    wait_for(&started, 1).await;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(dir.join("supervisor.lock"))
        .unwrap();
    let lock = noko_flock::LockFile::from_file(file);
    lock.lock(noko_flock::LockMode::Exclusive).unwrap();
    supervisor.disable("blocked");
    tokio::time::timeout(Duration::from_millis(200), async {
        while !stopped.load(Ordering::SeqCst) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    tokio::time::timeout(
        Duration::from_millis(200),
        supervisor.shutdown(Duration::from_millis(30)),
    )
    .await
    .unwrap();
    lock.unlock().unwrap();
}
