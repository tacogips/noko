use std::{collections::BTreeMap, sync::Arc, time::Duration};

use noko_events::{
    EventConfig, EventDispatcher, EventEnvelope, EventError, EventRule, EventSourceSpec,
    OverlapPolicy, contract::DispatchFuture, runtime_env::EnvironmentFrame, serve::EventServer,
    sources::registry::SourceDeps, validate::validate,
};
use tokio::sync::{Notify, mpsc};
use tokio_util::sync::CancellationToken;

struct NotifyOnDrop(Arc<Notify>);
impl Drop for NotifyOnDrop {
    fn drop(&mut self) {
        self.0.notify_one();
    }
}

struct BlockingDispatcher {
    entered: Arc<Notify>,
    dropped: Arc<Notify>,
}
impl EventDispatcher for BlockingDispatcher {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            let _guard = NotifyOnDrop(self.dropped.clone());
            self.entered.notify_one();
            std::future::pending::<Result<noko_events::DispatchOutcome, EventError>>().await
        })
    }
}

#[tokio::test]
async fn invalid_environment_frame_cancels_spawned_sources() {
    let root = tempfile::tempdir().unwrap();
    let event_root = root.path().canonicalize().unwrap();
    let mut supervisor = noko_app_core::supervisor::Supervisor::new(
        event_root.join("logs"),
        noko_redact::Redactor::default(),
    )
    .unwrap();
    let config = validate(EventConfig {
        event_root: Some(event_root.clone()),
        read_only: false,
        sources: vec![EventSourceSpec::Cron {
            id: "cron".into(),
            schedule: "* * * * * *".into(),
            paused: false,
            overlap_policy: OverlapPolicy::Skip,
        }],
        rules: vec![EventRule {
            id: "rule".into(),
            source: "cron".into(),
            workflow: "workflow".into(),
            input_template: serde_json::json!({}),
        }],
        env_names: vec![],
    })
    .unwrap();
    let entered = Arc::new(Notify::new());
    let dropped = Arc::new(Notify::new());
    let dispatcher = Arc::new(BlockingDispatcher {
        entered: entered.clone(),
        dropped: dropped.clone(),
    });
    let cancel = CancellationToken::new();
    let (sender, receiver) = mpsc::channel(1);
    let server = EventServer::run_with_environment(
        config,
        dispatcher,
        &mut supervisor,
        cancel.clone(),
        SourceDeps {
            event_root,
            receipts: None,
            read_only: false,
            event_plugins: None,
        },
        receiver,
    );
    let send_invalid = async {
        tokio::time::timeout(Duration::from_secs(3), entered.notified())
            .await
            .unwrap();
        sender
            .send(EnvironmentFrame {
                generation: 1,
                values: BTreeMap::from([("INVALID=NAME".into(), Some("value".into()))]),
            })
            .await
            .unwrap();
    };
    let (result, ()) = tokio::time::timeout(Duration::from_secs(4), async {
        tokio::join!(server, send_invalid)
    })
    .await
    .unwrap();
    assert!(matches!(result, Err(EventError::Invalid(_))));
    assert!(cancel.is_cancelled());
    // Observe cancellation of the active dispatch before asking the supervisor to shut down.
    tokio::time::timeout(Duration::from_secs(2), dropped.notified())
        .await
        .unwrap();
    supervisor.shutdown(Duration::from_millis(500)).await;
}
