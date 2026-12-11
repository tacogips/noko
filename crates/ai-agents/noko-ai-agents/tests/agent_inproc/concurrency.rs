use super::*;
use noko_ai_agents::{
    core::TurnInput,
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};

struct ControlledExecutor {
    started: Arc<tokio::sync::Notify>,
    cancelled: Arc<tokio::sync::Notify>,
    finish: Arc<tokio::sync::Notify>,
}
struct ControlledSession {
    started: Arc<tokio::sync::Notify>,
    cancelled: Arc<tokio::sync::Notify>,
    finish: Arc<tokio::sync::Notify>,
}
impl Executor for ControlledExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move {
            Ok(Box::new(ControlledSession {
                started: self.started.clone(),
                cancelled: self.cancelled.clone(),
                finish: self.finish.clone(),
            }) as Box<dyn Session>)
        })
    }
}
impl Session for ControlledSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        _: TurnInput,
        _: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            self.started.notify_one();
            cancel.cancelled().await;
            self.cancelled.notify_one();
            self.finish.notified().await;
            Err(AgentError::Cancelled)
        })
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        None
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}
fn controlled_host() -> (
    Arc<Host>,
    Arc<tokio::sync::Notify>,
    Arc<tokio::sync::Notify>,
    Arc<tokio::sync::Notify>,
) {
    let started = Arc::new(tokio::sync::Notify::new());
    let cancelled = Arc::new(tokio::sync::Notify::new());
    let finish = Arc::new(tokio::sync::Notify::new());
    let host = Host::new(
        Arc::new(ControlledExecutor {
            started: started.clone(),
            cancelled: cancelled.clone(),
            finish: finish.clone(),
        }),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: config(),
                permission_cancel_grace: Duration::from_millis(250),
                allowed_tool_kinds: Default::default(),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    );
    (Arc::new(host), started, cancelled, finish)
}
#[tokio::test]
async fn concurrent_v1_prompt_is_rejected_without_waiting() {
    let (host, started, _, finish) = controlled_host();
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":1}), None)
        .await
        .unwrap();
    let session = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap().to_owned();
    let first_host = host.clone();
    let first_id = id.clone();
    let first = tokio::spawn(async move {
        first_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":first_id,"prompt":"first"}),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), started.notified())
        .await
        .unwrap();
    let error = tokio::time::timeout(
        Duration::from_secs(1),
        host.client().connection().call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":"second"}),
        ),
    )
    .await
    .unwrap()
    .unwrap_err();
    assert_eq!(error.code, -32600);
    host.client()
        .connection()
        .notify("session/cancel", json!({"sessionId":id}))
        .unwrap();
    finish.notify_one();
    assert_eq!(first.await.unwrap().unwrap_err().code, -32800);
    host.close(Duration::from_secs(2)).await.unwrap();
}
#[tokio::test]
async fn v2_close_waits_for_cancelled_idle() {
    let (host, started, cancelled, finish) = controlled_host();
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let session = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap().to_owned();
    let mut updates = host.client().updates().subscribe(&id).await;
    host.client()
        .connection()
        .call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":"first"}),
        )
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), started.notified())
        .await
        .unwrap();
    let close_host = host.clone();
    let close_id = id.clone();
    let mut close = tokio::spawn(async move {
        close_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/close",
                json!({"sessionId":close_id}),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), cancelled.notified())
        .await
        .unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(30), &mut close)
            .await
            .is_err()
    );
    finish.notify_one();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), close)
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
        json!({})
    );
    let mut found = false;
    while let Ok(Some(frame)) =
        tokio::time::timeout(Duration::from_millis(100), updates.recv()).await
    {
        if frame["update"]["state"] == "idle" && frame["update"]["stopReason"] == "cancelled" {
            found = true;
            break;
        }
    }
    assert!(found, "close returned without cancelled idle update");
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn v2_cancel_immediately_after_acceptance_reaches_turn() {
    let (host, _started, cancelled, finish) = controlled_host();
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let session = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap();
    let mut updates = host.client().updates().subscribe(id).await;
    let response = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":"first"}),
        )
        .await
        .unwrap();
    assert!(response["messageId"].is_string());
    host.client()
        .connection()
        .notify("session/cancel", json!({"sessionId":id}))
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), cancelled.notified())
        .await
        .expect("accepted turn did not observe cancellation");
    finish.notify_one();
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let frame = updates.recv().await.expect("update stream closed");
            if frame["update"]["state"] == "idle" {
                assert_eq!(frame["update"]["stopReason"], "cancelled");
                break;
            }
        }
    })
    .await
    .expect("cancelled idle was not emitted");
    host.close(Duration::from_secs(2)).await.unwrap();
}
