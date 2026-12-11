use super::*;
use noko_ai_agents::{
    core::{AgentEvent, TurnInput},
    executor::{BoxFuture, ClientHandle, EventSink, Executor, Session},
};

struct ResponsiveHandler {
    events: Arc<std::sync::Mutex<Vec<String>>>,
    first: Arc<tokio::sync::Notify>,
    stream: Arc<tokio::sync::Notify>,
    release: Arc<tokio::sync::Notify>,
    count: std::sync::atomic::AtomicUsize,
}
impl ClientHandler for ResponsiveHandler {
    fn on_session_update_v1<'a>(
        &'a self,
        update: &'a serde_json::Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            if update["update"]["sessionUpdate"] == "agent_message_chunk" {
                self.events
                    .lock()
                    .unwrap()
                    .push(format!("update:{}", update["sessionId"].as_str().unwrap()));
                self.stream.notify_one();
            }
        })
    }
    fn handle_request<'a>(
        &'a self,
        _: CancellationToken,
        method: &'a str,
        params: serde_json::Value,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<serde_json::Value, noko_acp::wire::AcpError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            assert_eq!(method, "session/request_permission");
            self.events.lock().unwrap().push(format!(
                "permission:{}",
                params["sessionId"].as_str().unwrap()
            ));
            if self.count.fetch_add(1, std::sync::atomic::Ordering::SeqCst) == 0 {
                self.first.notify_one();
                self.release.notified().await;
            }
            Ok(json!({"outcome":{"outcome":"selected","optionId":"yes"}}))
        })
    }
}
struct PermissionExecutor;
struct PermissionSession(Arc<dyn ClientHandle>);
impl Executor for PermissionExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        Box::pin(async move { Ok(Box::new(PermissionSession(client)) as Box<dyn Session>) })
    }
}
impl Session for PermissionSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        _: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            sink.emit(AgentEvent::TextDelta("before".into())).await?;
            assert!(matches!(
                self.0
                    .request_permission(cancel, super::basics::permission_prompt())
                    .await,
                noko_ai_agents::core::PermissionDecision::Selected(_)
            ));
            Ok(TurnResult {
                result_text: "done".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            })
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
#[tokio::test]
async fn responsive_permissions_preserve_stream_order_and_connection_reuse() {
    let events = Arc::new(std::sync::Mutex::new(Vec::new()));
    let first = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let stream = Arc::new(tokio::sync::Notify::new());
    let mut cfg = config();
    cfg.permissions = PermissionMode::Ask;
    let host = Arc::new(Host::new(
        Arc::new(PermissionExecutor),
        Arc::new(ResponsiveHandler {
            events: events.clone(),
            first: first.clone(),
            stream: stream.clone(),
            release: release.clone(),
            count: std::sync::atomic::AtomicUsize::new(0),
        }),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: cfg,
                permission_cancel_grace: Duration::from_millis(250),
                allowed_tool_kinds: Default::default(),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    ));
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":1}), None)
        .await
        .unwrap();
    let conn = host.client().connection();
    let one = conn
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    let two = conn
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    let first_host = host.clone();
    let first_id = one.clone();
    let first_turn = tokio::spawn(async move {
        first_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":first_id,"prompt":"one"}),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), first.notified())
        .await
        .unwrap();
    let second_host = host.clone();
    let second_id = two.clone();
    let second_turn = tokio::spawn(async move {
        second_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":second_id,"prompt":"two"}),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let notified = stream.notified();
            if events.lock().unwrap().contains(&format!("update:{two}")) {
                break;
            }
            notified.await;
        }
    })
    .await
    .unwrap();
    release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), first_turn)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), second_turn)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    conn.call(
        &cancel,
        "session/prompt",
        json!({"sessionId":one,"prompt":"again"}),
    )
    .await
    .unwrap();
    let events = events.lock().unwrap().clone();
    for id in [&one, &two] {
        let update = events
            .iter()
            .position(|e| e == &format!("update:{id}"))
            .unwrap();
        let request = events
            .iter()
            .position(|e| e == &format!("permission:{id}"))
            .unwrap();
        assert!(update < request);
    }
    assert_eq!(
        events
            .iter()
            .filter(|e| e.starts_with("permission:"))
            .count(),
        3
    );
    host.close(Duration::from_secs(2)).await.unwrap();
}
