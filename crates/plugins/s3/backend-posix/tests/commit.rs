use noko_plugin_s3_backend_posix::{CrashPoint, PosixCommitOps, SyncEvent, SyncTraceHook};
use noko_plugin_s3_core::{BackendError, DurabilityMode};
use rustix::fs::{self, Mode, OFlags};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Trace {
    events: Mutex<Vec<SyncEvent>>,
    fail: Option<SyncEvent>,
}
impl SyncTraceHook for Trace {
    fn on_event(&self, event: SyncEvent) -> Result<(), BackendError> {
        self.events.lock().unwrap().push(event);
        if self.fail == Some(event) {
            Err(BackendError::Internal)
        } else {
            Ok(())
        }
    }
    fn on_crash_point(&self, _: CrashPoint) -> Result<(), BackendError> {
        Ok(())
    }
}
#[test]
fn durability_traces_follow_real_operations() {
    for (mode, expected) in [
        (DurabilityMode::Relaxed, vec![SyncEvent::PublishRename]),
        (
            DurabilityMode::Data,
            vec![SyncEvent::FileSync, SyncEvent::PublishRename],
        ),
        (
            DurabilityMode::Strict,
            vec![
                SyncEvent::FileSync,
                SyncEvent::PublishRename,
                SyncEvent::DirSync,
            ],
        ),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let fd = fs::open(
            dir.path(),
            OFlags::RDONLY | OFlags::DIRECTORY,
            Mode::empty(),
        )
        .unwrap();
        let trace = Arc::new(Trace::default());
        PosixCommitOps::new(mode, trace.clone())
            .commit(fd, "object", b"data")
            .unwrap();
        assert_eq!(*trace.events.lock().unwrap(), expected);
        assert_eq!(std::fs::read(dir.path().join("object")).unwrap(), b"data");
    }
}
#[test]
fn failed_sync_is_not_acknowledged() {
    for (mode, event) in [
        (DurabilityMode::Data, SyncEvent::FileSync),
        (DurabilityMode::Strict, SyncEvent::DirSync),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let fd = fs::open(
            dir.path(),
            OFlags::RDONLY | OFlags::DIRECTORY,
            Mode::empty(),
        )
        .unwrap();
        let trace = Arc::new(Trace {
            fail: Some(event),
            ..Trace::default()
        });
        assert!(
            PosixCommitOps::new(mode, trace)
                .commit(fd, "object", b"data")
                .is_err()
        );
        if event == SyncEvent::FileSync {
            assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
        } else {
            assert_eq!(std::fs::read(dir.path().join("object")).unwrap(), b"data");
        }
    }
}

#[cfg(unix)]
#[test]
fn leaf_symlink_is_rejected() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(outside.path(), b"original").unwrap();
    symlink(outside.path(), dir.path().join("object")).unwrap();
    let fd = fs::open(
        dir.path(),
        OFlags::RDONLY | OFlags::DIRECTORY,
        Mode::empty(),
    )
    .unwrap();
    assert_eq!(
        PosixCommitOps::new(DurabilityMode::Strict, Arc::new(Trace::default())).commit(
            fd,
            "object",
            b"overwrite"
        ),
        Err(BackendError::AccessDenied)
    );
    assert_eq!(std::fs::read(outside.path()).unwrap(), b"original");
}

#[test]
fn interrupted_commits_are_recovered() {
    use noko_plugin_s3_backend_posix::{FaultInjector, RecoverPendingCommits};
    for point in [
        CrashPoint::AfterStagingWrite,
        CrashPoint::AfterCommitRecord,
        CrashPoint::AfterPublishBeforeCleanup,
    ] {
        let dir = tempfile::tempdir().unwrap();
        let fd = fs::open(
            dir.path(),
            OFlags::RDONLY | OFlags::DIRECTORY,
            Mode::empty(),
        )
        .unwrap();
        let fault = FaultInjector {
            crash_point: Some(point),
            ..Default::default()
        };
        assert!(
            PosixCommitOps::new(DurabilityMode::Strict, Arc::new(fault))
                .commit(&fd, "object", b"data")
                .is_err()
        );
        assert_eq!(RecoverPendingCommits::default().recover(&fd).unwrap(), 1);
        if point == CrashPoint::AfterPublishBeforeCleanup {
            assert_eq!(std::fs::read(dir.path().join("object")).unwrap(), b"data");
        } else {
            assert!(!dir.path().join("object").exists());
        }
        assert_eq!(
            std::fs::read_dir(dir.path()).unwrap().count(),
            usize::from(point == CrashPoint::AfterPublishBeforeCleanup)
        );
    }
}

#[test]
fn recovery_cap_is_enforced_before_mutation() {
    use noko_plugin_s3_backend_posix::{FaultInjector, RecoverPendingCommits};
    let dir = tempfile::tempdir().unwrap();
    let fd = fs::open(
        dir.path(),
        OFlags::RDONLY | OFlags::DIRECTORY,
        Mode::empty(),
    )
    .unwrap();
    let fault = FaultInjector {
        crash_point: Some(CrashPoint::AfterCommitRecord),
        ..Default::default()
    };
    assert!(
        PosixCommitOps::new(DurabilityMode::Strict, Arc::new(fault))
            .commit(&fd, "object", b"data")
            .is_err()
    );
    assert_eq!(
        RecoverPendingCommits::new(0).recover(&fd),
        Err(BackendError::EntityTooLarge)
    );
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 2);
}

#[test]
fn concurrent_create_only_publication_never_replaces() {
    struct PublishBarrier(std::sync::Barrier);
    impl SyncTraceHook for PublishBarrier {
        fn on_event(&self, event: SyncEvent) -> Result<(), BackendError> {
            if event == SyncEvent::PublishRename {
                self.0.wait();
            }
            Ok(())
        }
        fn on_crash_point(&self, _: CrashPoint) -> Result<(), BackendError> {
            Ok(())
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::File::open(dir.path()).unwrap();
    let hook = Arc::new(PublishBarrier(std::sync::Barrier::new(2)));
    let results = std::thread::scope(|scope| {
        let first = scope.spawn(|| {
            PosixCommitOps::new(DurabilityMode::Relaxed, hook.clone())
                .commit_new(&root, "object", b"first")
        });
        let second = scope.spawn(|| {
            PosixCommitOps::new(DurabilityMode::Relaxed, hook.clone())
                .commit_new(&root, "object", b"second")
        });
        [first.join().unwrap(), second.join().unwrap()]
    });
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|r| **r == Err(BackendError::PreconditionFailed))
            .count(),
        1
    );
    let body = std::fs::read(dir.path().join("object")).unwrap();
    assert!(body == b"first" || body == b"second");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[test]
fn recovery_after_link_before_unlink_preserves_committed_object() {
    use noko_plugin_s3_backend_posix::{FaultInjector, RecoverPendingCommits};
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::File::open(dir.path()).unwrap();
    let fault = FaultInjector {
        crash_point: Some(CrashPoint::AfterLinkBeforeUnlink),
        ..Default::default()
    };
    assert!(
        PosixCommitOps::new(DurabilityMode::Strict, Arc::new(fault))
            .commit_new(&root, "object", b"data")
            .is_err()
    );
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 3);
    assert_eq!(RecoverPendingCommits::default().recover(&root).unwrap(), 1);
    assert_eq!(std::fs::read(dir.path().join("object")).unwrap(), b"data");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}
