use noko_chat::{ChatError, ChatPoller, InboundMessage, inbound::PollFuture};
use noko_events::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventRule, contract::DispatchFuture,
    sources::chat::ChatSource,
};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

struct ReplayingPoller;

impl ChatPoller for ReplayingPoller {
    fn poll<'a>(&'a self, _: Option<&'a str>, _: usize) -> PollFuture<'a> {
        Box::pin(async {
            Ok::<_, ChatError>((
                vec![InboundMessage {
                    platform: "slack".into(),
                    channel: "channel".into(),
                    message_id: "message".into(),
                    author_id: "author".into(),
                    author_is_bot: false,
                    text: "hello".into(),
                    mentions: vec![],
                    cursor: "cursor".into(),
                }],
                Some("cursor".into()),
            ))
        })
    }
}

struct CountingDispatcher(Arc<AtomicUsize>);

impl EventDispatcher for CountingDispatcher {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(DispatchOutcome::Dispatched {
                session_id: "session".into(),
            })
        })
    }
}

fn rule() -> EventRule {
    EventRule {
        id: "rule".into(),
        source: "source".into(),
        workflow: "workflow".into(),
        input_template: serde_json::json!({}),
    }
}

#[tokio::test]
async fn dedupe_chat_restart_without_receipts() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    for _ in 0..2 {
        let mut source = ChatSource::new("source".into(), ReplayingPoller, None)
            .with_persistence(&root, "cursor", None)
            .unwrap();
        source
            .poll_once(&[rule()], &dispatcher, false)
            .await
            .unwrap();
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn dedupe_chat_read_only_does_not_persist() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    let mut source = ChatSource::new("source".into(), ReplayingPoller, None)
        .with_persistence(&root, "cursor", None)
        .unwrap();
    source
        .poll_once(&[rule()], &dispatcher, true)
        .await
        .unwrap();
    assert!(
        !root
            .join(noko_events::dedupe::path_for_source("source"))
            .exists()
    );
    drop(source);
    let mut source = ChatSource::new("source".into(), ReplayingPoller, None)
        .with_persistence(&root, "cursor", None)
        .unwrap();
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn dedupe_webhooky_restart_without_receipts() {
    use noko_events::sources::webhooky::WebhookyIngest;

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    for _ in 0..2 {
        let mut source = WebhookyIngest::new("source".into(), false)
            .with_persistence(&root, None)
            .unwrap();
        source
            .ingest(
                br#"{"t":1,"payload":{"id":"message"}}"#,
                false,
                &[rule()],
                &dispatcher,
            )
            .await
            .unwrap();
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn dedupe_webhooky_read_only_then_writable_restart() {
    use noko_events::sources::webhooky::WebhookyIngest;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    let record = br#"{"t":1,"payload":{"id":"message"}}"#;
    let mut source = WebhookyIngest::new("source".into(), false)
        .with_persistence(&root, None)
        .unwrap();
    source
        .ingest(record, true, &[rule()], &dispatcher)
        .await
        .unwrap();
    assert!(
        !root
            .join(noko_events::dedupe::path_for_source("source"))
            .exists()
    );
    drop(source);
    for _ in 0..2 {
        let mut source = WebhookyIngest::new("source".into(), false)
            .with_persistence(&root, None)
            .unwrap();
        source
            .ingest(record, false, &[rule()], &dispatcher)
            .await
            .unwrap();
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[test]
fn dedupe_truncated_final_line_is_quarantined() {
    use noko_events::dedupe::{SeenSet, path_for_source};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    std::fs::write(root.join(path_for_source("source")), b"\"partial\"").unwrap();
    let mut seen = SeenSet::open(&root, "source", None).unwrap();
    assert!(!seen.contains("partial"));
    seen.insert("fresh".into()).unwrap();
    assert!(
        SeenSet::open(&root, "source", None)
            .unwrap()
            .contains("fresh")
    );
    assert!(std::fs::read_dir(root).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains("corrupt")
    }));
}

#[tokio::test]
async fn dedupe_webhooky_receipt_failure_does_not_redispatch() {
    use noko_events::sources::webhooky::WebhookyIngest;

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let receipts =
        Arc::new(noko_events::receipts::ReceiptLog::open(&root, "receipts.jsonl").unwrap());
    let mut source = WebhookyIngest::new("source".into(), false)
        .with_persistence(&root, Some(receipts))
        .unwrap();
    std::fs::create_dir(root.join("receipts.jsonl")).unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    let record = br#"{"t":1,"payload":{"id":"message"}}"#;
    assert!(
        source
            .ingest(record, false, &[rule()], &dispatcher)
            .await
            .is_err()
    );
    assert!(
        !source
            .ingest(record, false, &[rule()], &dispatcher)
            .await
            .unwrap()
    );
    drop(source);
    let mut reopened = WebhookyIngest::new("source".into(), false)
        .with_persistence(&root, None)
        .unwrap();
    assert!(
        !reopened
            .ingest(record, false, &[rule()], &dispatcher)
            .await
            .unwrap()
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn dedupe_corrupt_store_recovers_from_receipts() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let receipts =
        Arc::new(noko_events::receipts::ReceiptLog::open(&root, "receipts.jsonl").unwrap());
    let count = Arc::new(AtomicUsize::new(0));
    let dispatcher = CountingDispatcher(count.clone());
    let mut source = ChatSource::new("source".into(), ReplayingPoller, None)
        .with_persistence(&root, "cursor", Some(receipts.clone()))
        .unwrap();
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    drop(source);
    let path = root.join(noko_events::dedupe::path_for_source("source"));
    std::fs::write(&path, b"not valid json\n").unwrap();
    let mut source = ChatSource::new("source".into(), ReplayingPoller, None)
        .with_persistence(&root, "cursor", Some(receipts))
        .unwrap();
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert!(std::fs::read_dir(&root).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains("corrupt")
    }));
    drop(source);
    let mut third = ChatSource::new("source".into(), ReplayingPoller, None)
        .with_persistence(&root, "cursor", None)
        .unwrap();
    third
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[test]
fn dedupe_merges_receipts_into_valid_log_and_persists() {
    use noko_events::{EventReceipt, dedupe::SeenSet, receipts::ReceiptLog};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut seen = SeenSet::open(&root, "source", None).unwrap();
    seen.insert("older".into()).unwrap();
    let receipts = ReceiptLog::open(&root, "receipts.jsonl").unwrap();
    receipts
        .append(&EventReceipt {
            receipt_id: "r".into(),
            event_id: "newer".into(),
            envelope: EventEnvelope {
                source_id: "source".into(),
                event_id: "newer".into(),
                payload: serde_json::json!({}),
                occurred_at: 0,
            },
            rule_id: "rule".into(),
            outcome: DispatchOutcome::Dispatched {
                session_id: "s".into(),
            },
        })
        .unwrap();
    let mut merged = SeenSet::open(&root, "source", Some(&receipts)).unwrap();
    assert!(merged.contains("older") && merged.contains("newer"));
    merged.prepare().unwrap();
    let reopened = SeenSet::open(&root, "source", None).unwrap();
    assert!(reopened.contains("older") && reopened.contains("newer"));
}

#[test]
fn dedupe_append_failure_retains_key_and_repairs_on_next_insert() {
    use noko_events::dedupe::{SeenSet, path_for_source};
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut seen = SeenSet::open(&root, "source", None).unwrap();
    seen.prepare().unwrap();
    let path = root.join(path_for_source("source"));
    std::fs::remove_file(&path).unwrap();
    std::fs::create_dir(&path).unwrap();
    assert!(seen.insert("first".into()).is_err());
    assert!(seen.contains("first"));
    std::fs::remove_dir(&path).unwrap();
    seen.insert("second".into()).unwrap();
    let reopened = SeenSet::open(&root, "source", None).unwrap();
    assert!(reopened.contains("first") && reopened.contains("second"));
}

#[tokio::test]
async fn chat_finishes_batch_after_dedupe_append_failure() {
    struct BatchPoller;
    impl ChatPoller for BatchPoller {
        fn poll<'a>(&'a self, _: Option<&'a str>, _: usize) -> PollFuture<'a> {
            Box::pin(async {
                let messages = ["one", "two"]
                    .into_iter()
                    .map(|id| InboundMessage {
                        platform: "slack".into(),
                        channel: "channel".into(),
                        message_id: id.into(),
                        author_id: "author".into(),
                        author_is_bot: false,
                        text: "hello".into(),
                        mentions: vec![],
                        cursor: "cursor".into(),
                    })
                    .collect();
                Ok((messages, Some("cursor".into())))
            })
        }
    }
    struct BreakingDispatcher {
        path: std::path::PathBuf,
        count: AtomicUsize,
    }
    impl EventDispatcher for BreakingDispatcher {
        fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
            Box::pin(async move {
                if self.count.fetch_add(1, Ordering::SeqCst) == 0 {
                    std::fs::remove_file(&self.path).unwrap();
                    std::fs::create_dir(&self.path).unwrap();
                }
                Ok(DispatchOutcome::Dispatched {
                    session_id: "session".into(),
                })
            })
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let dispatcher = BreakingDispatcher {
        path: root.join(noko_events::dedupe::path_for_source("source")),
        count: AtomicUsize::new(0),
    };
    let mut source = ChatSource::new("source".into(), BatchPoller, None)
        .with_persistence(&root, "cursor", None)
        .unwrap();
    assert!(
        source
            .poll_once(&[rule()], &dispatcher, false)
            .await
            .is_err()
    );
    assert_eq!(dispatcher.count.load(Ordering::SeqCst), 2);
    assert_eq!(source.cursor(), None);
    std::fs::remove_dir(&dispatcher.path).unwrap();
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    assert_eq!(dispatcher.count.load(Ordering::SeqCst), 2);
    assert_eq!(source.cursor(), Some("cursor"));
}
