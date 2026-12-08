//! A failed credential-bearing source restarts without an environment update.
use std::{collections::BTreeMap, sync::Arc, time::Duration};

use noko_events::{
    EventConfig, EventDispatcher, EventEnvelope, EventError, EventRule, EventSourceSpec,
    contract::DispatchFuture, serve::EventServer, sources::registry::SourceDeps,
    validate::validate,
};
use tokio_util::sync::CancellationToken;

struct Ignore;
impl EventDispatcher for Ignore {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(std::future::pending::<
            Result<noko_events::DispatchOutcome, EventError>,
        >())
    }
}

#[tokio::test]
async fn chat_source_recovers_after_a_runtime_error() {
    let root = tempfile::tempdir().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    // An unreadable cursor makes the first run fail before it polls.
    std::fs::write(event_root.join("cursor"), [0xff]).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let config = validate(EventConfig {
        event_root: Some(event_root.clone()),
        read_only: false,
        sources: vec![EventSourceSpec::Telegram {
            id: "chat".into(),
            base_url,
            token_env: "CHAT_TOKEN".into(),
            cursor_path: "cursor".into(),
            overlap_policy: None,
        }],
        rules: vec![EventRule {
            id: "rule".into(),
            source: "chat".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        env_names: vec![],
    })
    .unwrap();
    let mut supervisor = noko_app_core::supervisor::Supervisor::new(
        event_root.join("logs"),
        noko_redact::Redactor::default(),
    )
    .unwrap();
    let cancel = CancellationToken::new();
    let (_frames, receiver) = tokio::sync::mpsc::channel(1);
    let server = EventServer::run_with_baseline_environment(
        config,
        Arc::new(Ignore),
        &mut supervisor,
        cancel.clone(),
        SourceDeps {
            event_root: event_root.clone(),
            receipts: None,
            read_only: false,
            event_plugins: None,
        },
        receiver,
        BTreeMap::from([("CHAT_TOKEN".into(), "1:synthetic".into())]),
    );
    let recover = async {
        assert!(
            tokio::time::timeout(Duration::from_millis(200), listener.accept())
                .await
                .is_err(),
            "a source with an invalid cursor must not poll"
        );
        std::fs::write(event_root.join("cursor"), b"1").unwrap();
        let polled = tokio::time::timeout(Duration::from_secs(20), listener.accept()).await;
        cancel.cancel();
        polled.expect("the source must restart and poll").unwrap();
    };
    let (result, ()) = tokio::join!(server, recover);
    result.unwrap();
    supervisor.shutdown(Duration::from_secs(2)).await;
}
