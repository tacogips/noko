use noko_events::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventRule,
    contract::DispatchFuture,
    sources::{
        matrix::{MatrixHttp, MatrixHttpFuture, MatrixPoller},
        registry::{SourceDeps, matrix_poll_and_commit},
    },
};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

struct Http;
impl MatrixHttp for Http {
    fn get<'a>(
        &'a self,
        _: http::Request<bytes::Bytes>,
        _: &'a CancellationToken,
    ) -> MatrixHttpFuture<'a> {
        Box::pin(async {
            Ok(br#"{"next_batch":"next","rooms":{"join":{"!room":{"timeline":{"events":[{"event_id":"$a"},{"event_id":"$b"}]}}}}}"#.to_vec())
        })
    }
}
struct Dispatch {
    seen: Arc<Mutex<Vec<String>>>,
    cancel: Option<CancellationToken>,
    root: std::path::PathBuf,
}
impl EventDispatcher for Dispatch {
    fn dispatch<'a>(&'a self, event: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            let cursor = std::fs::read(self.root.join("cursor")).unwrap();
            assert_ne!(cursor, b"next");
            if event.event_id.ends_with("$b")
                && let Some(cancel) = &self.cancel
            {
                cancel.cancel();
                std::future::pending::<()>().await;
            }
            self.seen.lock().unwrap().push(event.event_id.clone());
            Ok(DispatchOutcome::Dispatched {
                session_id: "session".into(),
            })
        })
    }
}
fn setup(root: &std::path::Path) -> (MatrixPoller, SourceDeps, EventRule) {
    (
        MatrixPoller::with_transport(
            "https://example.invalid",
            noko_chat::SecretString::new("synthetic".into()),
            Arc::new(Http),
        )
        .unwrap(),
        SourceDeps {
            event_root: root.to_owned(),
            receipts: None,
            read_only: false,
            event_plugins: None,
        },
        EventRule {
            id: "r".into(),
            source: "s".into(),
            workflow: "w".into(),
            input_template: serde_json::json!({}),
        },
    )
}
#[tokio::test]
async fn matrix_first_sync_skips_history() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let (poller, deps, rule) = setup(&root);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let dispatcher = Dispatch {
        seen: seen.clone(),
        cancel: None,
        root: root.clone(),
    };
    assert!(
        matrix_poll_and_commit(
            &poller,
            "s",
            "cursor",
            &deps,
            &[rule],
            &dispatcher,
            &CancellationToken::new()
        )
        .await
        .unwrap()
    );
    assert!(seen.lock().unwrap().is_empty());
    assert_eq!(std::fs::read(dir.path().join("cursor")).unwrap(), b"next");
}
#[tokio::test]
async fn matrix_cancel_and_resume_exact_batch() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("cursor"), b"old").unwrap();
    let root = dir.path().canonicalize().unwrap();
    let (poller, deps, rule) = setup(&root);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let cancel = CancellationToken::new();
    let dispatcher = Dispatch {
        seen: seen.clone(),
        cancel: Some(cancel.clone()),
        root: root.clone(),
    };
    assert!(
        !matrix_poll_and_commit(
            &poller,
            "s",
            "cursor",
            &deps,
            std::slice::from_ref(&rule),
            &dispatcher,
            &cancel
        )
        .await
        .unwrap()
    );
    assert_ne!(std::fs::read(dir.path().join("cursor")).unwrap(), b"next");
    let dispatcher = Dispatch {
        seen: seen.clone(),
        cancel: None,
        root: root.clone(),
    };
    assert!(
        matrix_poll_and_commit(
            &poller,
            "s",
            "cursor",
            &deps,
            &[rule],
            &dispatcher,
            &CancellationToken::new()
        )
        .await
        .unwrap()
    );
    assert_eq!(*seen.lock().unwrap(), vec!["s:$a", "s:$b"]);
    assert_eq!(std::fs::read(dir.path().join("cursor")).unwrap(), b"next");
}

#[test]
fn matrix_cursor_size_limit_preserves_readable_snapshot() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = noko_events::cursors::CursorStore::open(&root).unwrap();
    let maximum = vec![b'x'; 8 * 1024 * 1024];
    store.write("cursor", &maximum).unwrap();
    assert_eq!(store.read("cursor").unwrap(), maximum);
    let oversized = vec![b'x'; 8 * 1024 * 1024 + 1];
    assert!(store.write("cursor", &oversized).is_err());
    assert_eq!(store.read("cursor").unwrap(), maximum);
}
