use noko_events::{
    OverlapPolicy,
    sources::{cron::CronOverlap, file_change::FileSnapshot},
};
#[test]
fn cron_overlap_skip_policy() {
    let mut c = CronOverlap::default();
    assert!(c.admit(OverlapPolicy::Skip));
    assert!(!c.admit(OverlapPolicy::Skip));
    c.settle();
    assert!(c.admit(OverlapPolicy::Skip));
}
#[test]
fn file_change_detects_modify_once() {
    let d = tempfile::tempdir().unwrap();
    std::fs::write(d.path().join("a"), b"one").unwrap();
    let mut s = FileSnapshot::new(10);
    assert!(
        s.poll(&d.path().canonicalize().unwrap())
            .unwrap()
            .is_empty()
    );
    std::fs::write(d.path().join("a"), b"two changed").unwrap();
    assert_eq!(s.poll(&d.path().canonicalize().unwrap()).unwrap().len(), 1);
    assert!(
        s.poll(&d.path().canonicalize().unwrap())
            .unwrap()
            .is_empty()
    );
}
#[tokio::test]
async fn serve_shutdown_bounded() {
    use noko_events::{
        EventConfig, EventDispatcher, EventEnvelope, EventError, EventRule, EventSourceSpec,
        contract::DispatchFuture, serve::EventServer, validate::validate,
    };
    use std::{sync::Arc, time::Duration};
    struct Blocking(Arc<tokio::sync::Notify>);
    impl EventDispatcher for Blocking {
        fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
            Box::pin(async move {
                self.0.notify_one();
                std::future::pending::<Result<noko_events::DispatchOutcome, EventError>>().await
            })
        }
    }
    let d = tempfile::tempdir().unwrap();
    let mut supervisor = noko_app_core::supervisor::Supervisor::new(
        d.path().canonicalize().unwrap().join("logs"),
        noko_redact::Redactor::default(),
    )
    .unwrap();
    let config = EventConfig {
        event_root: Some(d.path().canonicalize().unwrap()),
        read_only: false,
        sources: vec![
            EventSourceSpec::Cron {
                id: "cron".into(),
                schedule: "* * * * * *".into(),
                paused: false,
                overlap_policy: OverlapPolicy::Skip,
            },
            serde_json::from_value(
                serde_json::json!({"kind":"webhooky","id":"relay","fetch_uuid":"fixture"}),
            )
            .unwrap(),
        ],
        rules: vec![EventRule {
            id: "rule".into(),
            source: "cron".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        env_names: vec![],
    };
    let cancel = tokio_util::sync::CancellationToken::new();
    let entered = Arc::new(tokio::sync::Notify::new());
    let watcher = async {
        tokio::time::timeout(Duration::from_secs(3), entered.notified())
            .await
            .unwrap();
        cancel.cancel();
    };
    let run = EventServer::run(
        validate(config).unwrap(),
        Arc::new(Blocking(entered.clone())),
        &mut supervisor,
        cancel.clone(),
        None,
    );
    tokio::time::timeout(Duration::from_secs(4), async {
        let (result, ()) = tokio::join!(run, watcher);
        result.unwrap();
    })
    .await
    .unwrap();
    tokio::time::timeout(
        Duration::from_secs(1),
        supervisor.shutdown(Duration::from_millis(500)),
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn cron_skip_policy_runs_through_registry() {
    use noko_events::{
        EventDispatcher, EventEnvelope, EventError, EventRule, EventSourceSpec,
        contract::DispatchFuture,
        sources::registry::{SourceDeps, build},
    };
    use std::{
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };
    struct Slow(Arc<AtomicUsize>);
    impl EventDispatcher for Slow {
        fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
            Box::pin(async move {
                self.0.fetch_add(1, Ordering::SeqCst);
                std::future::pending::<Result<noko_events::DispatchOutcome, EventError>>().await
            })
        }
    }
    let root = tempfile::tempdir().unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let source = build(
        &EventSourceSpec::Cron {
            id: "cron".into(),
            schedule: "* * * * * *".into(),
            paused: false,
            overlap_policy: OverlapPolicy::Skip,
        },
        SourceDeps {
            event_plugins: None,
            event_root: root.path().canonicalize().unwrap(),
            receipts: None,
            read_only: false,
        },
    )
    .unwrap();
    let cancel = tokio_util::sync::CancellationToken::new();
    let run = source.run(
        vec![EventRule {
            id: "rule".into(),
            source: "cron".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        Arc::new(Slow(count.clone())),
        cancel.clone(),
    );
    let watch = async {
        tokio::time::sleep(Duration::from_millis(2300)).await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(run, watch);
    result.unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[test]
fn file_change_rejects_escape_and_skips_limits() {
    use noko_events::{
        EventSourceSpec,
        sources::registry::{SourceDeps, build},
    };
    let root = tempfile::tempdir().unwrap();
    let deps = SourceDeps {
        event_plugins: None,
        event_root: root.path().canonicalize().unwrap(),
        receipts: None,
        read_only: false,
    };
    for path in ["../outside", "/tmp"] {
        assert!(
            build(
                &EventSourceSpec::FileChange {
                    id: "f".into(),
                    path: path.into(),
                    overlap_policy: None,
                    paused: false
                },
                deps.clone()
            )
            .is_err()
        );
    }
    std::fs::create_dir(root.path().join("files")).unwrap();
    let files = root.path().canonicalize().unwrap().join("files");
    std::fs::write(files.join("small"), b"a").unwrap();
    let huge = std::fs::File::create(files.join("huge")).unwrap();
    huge.set_len(64 * 1024 * 1024 + 1).unwrap();
    let mut snapshot = FileSnapshot::new(10);
    assert!(snapshot.poll(&files).unwrap().is_empty());
    std::fs::write(files.join("small"), b"changed").unwrap();
    assert_eq!(
        snapshot.poll(&files).unwrap(),
        vec![std::path::PathBuf::from("small")]
    );
    std::fs::remove_file(files.join("huge")).unwrap();
    let mut bounded = FileSnapshot::new(1);
    assert!(bounded.poll(&files).unwrap().is_empty());
    std::fs::write(files.join("small"), b"another change").unwrap();
    std::fs::write(files.join("extra"), b"extra").unwrap();
    assert!(bounded.poll(&files).unwrap().is_empty());
    std::fs::remove_file(files.join("extra")).unwrap();
    assert_eq!(
        bounded.poll(&files).unwrap(),
        vec![std::path::PathBuf::from("small")]
    );
}

#[tokio::test]
async fn file_change_ids_are_distinct_and_dispatch_errors_do_not_stop_source() {
    use noko_events::{
        EventDispatcher, EventEnvelope, EventError, EventRule, EventSourceSpec,
        contract::DispatchFuture,
        sources::registry::{SourceDeps, build},
    };
    use std::{
        sync::{Arc, Mutex},
        time::Duration,
    };
    struct Collect(Arc<Mutex<Vec<String>>>);
    impl EventDispatcher for Collect {
        fn dispatch<'a>(
            &'a self,
            envelope: &'a EventEnvelope,
            _: &'a EventRule,
        ) -> DispatchFuture<'a> {
            Box::pin(async move {
                self.0.lock().unwrap().push(envelope.event_id.clone());
                Err(EventError::Invalid("synthetic failure".into()))
            })
        }
    }
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("watch")).unwrap();
    let deps = SourceDeps {
        event_plugins: None,
        event_root: root.path().canonicalize().unwrap(),
        receipts: None,
        read_only: false,
    };
    let source = build(
        &EventSourceSpec::FileChange {
            id: "f".into(),
            path: "watch".into(),
            paused: false,
            overlap_policy: None,
        },
        deps,
    )
    .unwrap();
    let ids = Arc::new(Mutex::new(Vec::new()));
    let cancel = tokio_util::sync::CancellationToken::new();
    let run = source.run(
        vec![EventRule {
            id: "rule".into(),
            source: "f".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        Arc::new(Collect(ids.clone())),
        cancel.clone(),
    );
    let watch = async {
        tokio::time::sleep(Duration::from_millis(200)).await;
        std::fs::write(root.path().join("watch/a"), b"a").unwrap();
        std::fs::write(root.path().join("watch/b"), b"b").unwrap();
        tokio::time::sleep(Duration::from_millis(1200)).await;
        std::fs::write(root.path().join("watch/c"), b"c").unwrap();
        tokio::time::sleep(Duration::from_millis(1200)).await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(run, watch);
    result.unwrap();
    let ids = ids.lock().unwrap();
    assert_eq!(ids.len(), 3);
    assert_ne!(ids[0], ids[1]);
    let receipts = noko_events::receipts::ReceiptLog::open(
        &root.path().canonicalize().unwrap(),
        "receipts.jsonl",
    )
    .unwrap()
    .read_all()
    .unwrap();
    assert_eq!(receipts.len(), 3);
    assert!(receipts.iter().all(|receipt| matches!(&receipt.outcome, noko_events::DispatchOutcome::Failed { reason } if reason == "synthetic failure")));
    assert_eq!(
        receipts
            .iter()
            .map(|receipt| &receipt.event_id)
            .collect::<Vec<_>>(),
        ids.iter().collect::<Vec<_>>()
    );
    for id in ids.iter() {
        assert_eq!(uuid::Uuid::parse_str(id).unwrap().get_version_num(), 7);
    }
}

#[cfg(unix)]
#[test]
fn file_deleted_between_inventory_and_stat_is_skipped() {
    use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    struct Delete {
        path: std::path::PathBuf,
        armed: AtomicBool,
    }
    impl FaultHooks for Delete {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if matches!(point, FaultPoint::LeafFile) && self.armed.swap(false, Ordering::SeqCst) {
                std::fs::remove_file(&self.path).unwrap();
            }
            Ok(())
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("file");
    std::fs::write(&path, b"before").unwrap();
    let hook = Arc::new(Delete {
        path: path.clone(),
        armed: AtomicBool::new(false),
    });
    let root = Root::open(
        &dir.path().canonicalize().unwrap(),
        true,
        Some(hook.clone()),
    )
    .unwrap();
    let mut snapshot = FileSnapshot::new(10);
    snapshot.poll_root(&root).unwrap();
    hook.armed.store(true, Ordering::SeqCst);
    assert!(snapshot.poll_root(&root).unwrap().is_empty());
    std::fs::write(&path, b"after deletion").unwrap();
    assert_eq!(
        snapshot.poll_root(&root).unwrap(),
        vec![std::path::PathBuf::from("file")]
    );
}

#[tokio::test]
async fn file_source_survives_root_removal() {
    use noko_events::{
        EventDispatcher, EventEnvelope, EventRule, EventSourceSpec,
        contract::DispatchFuture,
        sources::registry::{SourceDeps, build},
    };
    use std::{sync::Arc, time::Duration};
    struct Sink;
    impl EventDispatcher for Sink {
        fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
            Box::pin(async {
                Ok(noko_events::DispatchOutcome::Skipped {
                    reason: String::new(),
                })
            })
        }
    }
    let parent = tempfile::tempdir().unwrap();
    let root = parent.path().canonicalize().unwrap().join("root");
    std::fs::create_dir_all(root.join("watch")).unwrap();
    let source = build(
        &EventSourceSpec::FileChange {
            id: "s".into(),
            path: "watch".into(),
            overlap_policy: None,
            paused: false,
        },
        SourceDeps {
            event_plugins: None,
            event_root: root.clone(),
            receipts: None,
            read_only: true,
        },
    )
    .unwrap();
    let cancel = tokio_util::sync::CancellationToken::new();
    let future = source.run(vec![], Arc::new(Sink), cancel.clone());
    let task = tokio::spawn(future);
    tokio::time::sleep(Duration::from_millis(100)).await;
    std::fs::remove_dir_all(root).unwrap();
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert!(!task.is_finished());
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(2), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}
