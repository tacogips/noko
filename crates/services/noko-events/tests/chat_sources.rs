use noko_chat::{ChatError, ChatPoller, DiscordFilters, InboundMessage, inbound::PollFuture};
use noko_events::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventError, EventRule,
    contract::DispatchFuture, sources::chat::ChatSource,
};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

struct Poller {
    error: bool,
}
impl ChatPoller for Poller {
    fn poll<'a>(&'a self, _: Option<&'a str>, _: usize) -> PollFuture<'a> {
        Box::pin(async move {
            if self.error {
                return Err(ChatError::Transport("secret-token".into()));
            }
            Ok((
                vec![InboundMessage {
                    platform: "slack".into(),
                    channel: "c".into(),
                    message_id: "m".into(),
                    author_id: "u".into(),
                    author_is_bot: false,
                    text: "hello".into(),
                    mentions: vec![],
                    cursor: "1".into(),
                }],
                Some("1".into()),
            ))
        })
    }
}
struct Dispatcher(Arc<AtomicUsize>);
impl EventDispatcher for Dispatcher {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(DispatchOutcome::Dispatched {
                session_id: "s".into(),
            })
        })
    }
}
fn rule() -> EventRule {
    EventRule {
        id: "r".into(),
        source: "s".into(),
        workflow: "w".into(),
        input_template: serde_json::json!({}),
    }
}
#[tokio::test]
async fn slack_source_dedupes() {
    let count = Arc::new(AtomicUsize::new(0));
    let mut source = ChatSource::new("s".into(), Poller { error: false }, None);
    let dispatcher = Dispatcher(count.clone());
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    source
        .poll_once(&[rule()], &dispatcher, false)
        .await
        .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(source.cursor(), Some("1"));
}
#[test]
fn discord_missing_app_id_rejected() {
    assert!(DiscordFilters::new(false, true, false, None).is_err());
}
#[tokio::test]
async fn tokens_scrubbed_in_errors() {
    let mut source = ChatSource::new("s".into(), Poller { error: true }, None);
    let error = source
        .poll_once(&[], &Dispatcher(Arc::new(AtomicUsize::new(0))), false)
        .await
        .unwrap_err();
    assert!(!error.to_string().contains("secret-token"));
}
#[tokio::test]
async fn telegram_source_commits_after_settle() {
    struct Pending;
    impl EventDispatcher for Pending {
        fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
            Box::pin(std::future::pending::<Result<DispatchOutcome, EventError>>())
        }
    }
    struct TelegramPoller;
    impl ChatPoller for TelegramPoller {
        fn poll<'a>(&'a self, _: Option<&'a str>, _: usize) -> PollFuture<'a> {
            Box::pin(async {
                Ok((
                    vec![InboundMessage {
                        platform: "telegram".into(),
                        channel: "c".into(),
                        message_id: "m".into(),
                        author_id: "u".into(),
                        author_is_bot: false,
                        text: "hello".into(),
                        mentions: vec![],
                        cursor: "42".into(),
                    }],
                    Some("42".into()),
                ))
            })
        }
    }
    let mut source = ChatSource::new("s".into(), TelegramPoller, None);
    assert!(
        tokio::time::timeout(
            std::time::Duration::from_millis(20),
            source.poll_once(&[rule()], &Pending, false)
        )
        .await
        .is_err()
    );
    assert_eq!(source.cursor(), None);
    source
        .poll_once(&[rule()], &Dispatcher(Arc::new(AtomicUsize::new(0))), false)
        .await
        .unwrap();
    assert_eq!(source.cursor(), Some("42"));
}

#[tokio::test]
async fn chat_cursor_and_receipts_survive_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let receipts =
        Arc::new(noko_events::receipts::ReceiptLog::open(&root, "receipts.jsonl").unwrap());
    let counter = Arc::new(AtomicUsize::new(0));
    let mut source = ChatSource::new("s".into(), Poller { error: false }, None)
        .with_persistence(&root, "cursor", Some(receipts.clone()))
        .unwrap();
    source
        .poll_once(&[rule()], &Dispatcher(counter), false)
        .await
        .unwrap();
    let reopened = ChatSource::new("s".into(), Poller { error: false }, None)
        .with_persistence(&root, "cursor", Some(receipts.clone()))
        .unwrap();
    assert_eq!(reopened.cursor(), Some("1"));
    let entries = receipts.read_all().unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].event_id, "s:m");
}

#[tokio::test]
async fn matrix_since_token_advances() {
    use noko_events::sources::matrix::{MatrixHttp, MatrixHttpFuture, MatrixPoller};
    use std::sync::Mutex;
    use tokio_util::sync::CancellationToken;
    struct Transport(Arc<Mutex<Vec<String>>>);
    impl MatrixHttp for Transport {
        fn get<'a>(
            &'a self,
            request: http::Request<bytes::Bytes>,
            _: &'a CancellationToken,
        ) -> MatrixHttpFuture<'a> {
            assert_eq!(
                request.headers()[http::header::AUTHORIZATION],
                "Bearer synthetic-token"
            );
            self.0.lock().unwrap().push(request.uri().to_string());
            Box::pin(async { Ok(br#"{"next_batch":"next"}"#.to_vec()) })
        }
    }
    let calls = Arc::new(Mutex::new(Vec::new()));
    let poller = MatrixPoller::with_transport(
        "https://example.invalid",
        noko_chat::SecretString::new("synthetic-token".into()),
        Arc::new(Transport(calls.clone())),
    )
    .unwrap();
    let cancel = CancellationToken::new();
    let (_, next) = poller.poll(None, &cancel).await.unwrap();
    assert_eq!(next, "next");
    poller.poll(Some(&next), &cancel).await.unwrap();
    assert!(calls.lock().unwrap()[1].contains("since=next"));
}

#[test]
fn matrix_empty_sync_has_no_events_and_timeline_carries_cursor() {
    use noko_events::sources::registry::matrix_events;
    assert!(
        matrix_events(
            "s",
            "n",
            &serde_json::json!({"next_batch":"n", "rooms":{"join":{}}})
        )
        .is_empty()
    );
    let events = matrix_events(
        "s",
        "n",
        &serde_json::json!({"rooms":{"join":{"!room":{"timeline":{"events":[{"event_id":"$a"}, {"event_id":"$b"}]}}}}}),
    );
    assert_eq!(events.len(), 2);
    assert_eq!(events[0].payload["since"], "n");
}

#[tokio::test]
async fn matrix_empty_sync_dispatches_nothing_with_injected_transport() {
    use noko_events::sources::{
        matrix::{MatrixHttp, MatrixHttpFuture, MatrixPoller},
        registry::{SourceDeps, dispatch_matrix_events},
    };
    use tokio_util::sync::CancellationToken;
    struct Empty;
    impl MatrixHttp for Empty {
        fn get<'a>(
            &'a self,
            _: http::Request<bytes::Bytes>,
            _: &'a CancellationToken,
        ) -> MatrixHttpFuture<'a> {
            Box::pin(async { Ok(br#"{"next_batch":"next","rooms":{"join":{}}}"#.to_vec()) })
        }
    }
    let poller = MatrixPoller::with_transport(
        "https://example.invalid",
        noko_chat::SecretString::new("synthetic".into()),
        Arc::new(Empty),
    )
    .unwrap();
    let cancel = CancellationToken::new();
    let (payload, next) = poller.poll(None, &cancel).await.unwrap();
    let count = Arc::new(AtomicUsize::new(0));
    let dir = tempfile::tempdir().unwrap();
    let deps = SourceDeps {
        event_root: dir.path().to_owned(),
        receipts: None,
        read_only: false,
        event_plugins: None,
    };
    dispatch_matrix_events(
        "s",
        &next,
        &payload,
        &[rule()],
        &Dispatcher(count.clone()),
        &deps,
        &cancel,
    )
    .await
    .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 0);
}
