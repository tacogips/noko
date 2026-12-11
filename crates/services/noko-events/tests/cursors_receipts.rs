use noko_events::{
    DispatchFuture, DispatchOutcome, EventDispatcher, EventEnvelope, EventReceipt, EventRule,
    cursors::CursorStore, receipts::ReceiptLog, replay::replay,
};
fn receipt() -> EventReceipt {
    EventReceipt {
        receipt_id: "r".into(),
        event_id: "e".into(),
        envelope: EventEnvelope {
            source_id: "s".into(),
            event_id: "e".into(),
            payload: serde_json::json!({}),
            occurred_at: 0,
        },
        rule_id: "rule".into(),
        outcome: DispatchOutcome::Skipped {
            reason: "test".into(),
        },
    }
}
#[test]
fn cursor_rejects_traversal() {
    let d = tempfile::tempdir().unwrap();
    let store = CursorStore::open(&d.path().canonicalize().unwrap()).unwrap();
    assert!(store.write("../escape", b"x").is_err());
}
#[cfg(unix)]
#[test]
fn cursor_rejects_symlink_ancestor() {
    let d = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    std::os::unix::fs::symlink(outside.path(), d.path().join("link")).unwrap();
    assert!(
        CursorStore::open(&d.path().canonicalize().unwrap())
            .unwrap()
            .write("link/cursor", b"x")
            .is_err()
    );
}
#[tokio::test]
async fn offset_persisted_only_after_dispatch_settles() {
    let d = tempfile::tempdir().unwrap();
    let s = CursorStore::open(&d.path().canonicalize().unwrap()).unwrap();
    let err = s
        .commit_after_settle(
            "offset",
            b"1",
            vec![async { Err(noko_events::EventError::Invalid("failed".into())) }],
        )
        .await;
    assert!(err.is_err());
    assert!(!d.path().join("offset").exists());
}
#[tokio::test]
async fn read_only_replay_has_no_side_effects() {
    let d = tempfile::tempdir().unwrap();
    let log = ReceiptLog::open(&d.path().canonicalize().unwrap(), "receipts").unwrap();
    log.append(&receipt()).unwrap();
    let result = replay(&log, "r", true, &Dispatcher, &[]).await.unwrap();
    assert_eq!(result, receipt());
    assert_eq!(log.read_all().unwrap().len(), 1);
}
#[test]
fn receipts_roundtrip() {
    let d = tempfile::tempdir().unwrap();
    let log = ReceiptLog::open(&d.path().canonicalize().unwrap(), "receipts").unwrap();
    log.append(&receipt()).unwrap();
    assert_eq!(log.read_all().unwrap(), vec![receipt()]);
}

#[tokio::test]
async fn batch_dispatches_are_polled_concurrently() {
    use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
    let d = tempfile::tempdir().unwrap();
    let store = CursorStore::open(&d.path().canonicalize().unwrap()).unwrap();
    let notify = Arc::new(tokio::sync::Notify::new());
    let waiting = notify.clone();
    let wake = notify.clone();
    type Dispatch = Pin<Box<dyn Future<Output = Result<(), noko_events::EventError>>>>;
    let futures: Vec<Dispatch> = vec![
        Box::pin(async move {
            waiting.notified().await;
            Ok(())
        }),
        Box::pin(async move {
            wake.notify_one();
            Ok(())
        }),
    ];
    tokio::time::timeout(
        Duration::from_secs(1),
        store.commit_after_settle("offset", b"1", futures),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(store.read("offset").unwrap(), b"1");
}

struct Dispatcher;
impl EventDispatcher for Dispatcher {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async {
            Ok(DispatchOutcome::Dispatched {
                session_id: "session".into(),
            })
        })
    }
}
#[tokio::test]
async fn replay_uses_stored_envelope_and_rule() {
    let d = tempfile::tempdir().unwrap();
    let log = ReceiptLog::open(&d.path().canonicalize().unwrap(), "receipts").unwrap();
    log.append(&receipt()).unwrap();
    let rule = EventRule {
        id: "rule".into(),
        source: "s".into(),
        workflow: "w".into(),
        input_template: serde_json::json!({}),
    };
    let result = replay(&log, "r", false, &Dispatcher, &[rule])
        .await
        .unwrap();
    assert_eq!(result.envelope, receipt().envelope);
    assert_eq!(result.rule_id, "rule");
    assert!(matches!(result.outcome, DispatchOutcome::Dispatched { .. }));
    assert_eq!(log.read_all().unwrap().len(), 2);
}
#[tokio::test]
async fn pending_dispatch_does_not_commit_offset() {
    let d = tempfile::tempdir().unwrap();
    let store = CursorStore::open(&d.path().canonicalize().unwrap()).unwrap();
    let (tx, rx) = tokio::sync::oneshot::channel();
    let future = store.commit_after_settle(
        "offset",
        b"1",
        vec![async {
            rx.await
                .map_err(|e| noko_events::EventError::Invalid(e.to_string()))
        }],
    );
    tokio::pin!(future);
    tokio::select! { _ = &mut future => panic!("completed while dispatch pending"), _ = tokio::task::yield_now() => {} }
    assert!(!d.path().join("offset").exists());
    tx.send(()).unwrap();
    future.await.unwrap();
    assert_eq!(store.read("offset").unwrap(), b"1");
}
