use super::*;

pub(super) struct CallbackDrop(pub(super) Arc<std::sync::atomic::AtomicUsize>);
impl Drop for CallbackDrop {
    fn drop(&mut self) {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}
struct PendingCallbacks(Arc<std::sync::atomic::AtomicUsize>);
impl ClientHandler for PendingCallbacks {
    fn on_session_update_v1<'a>(
        &'a self,
        _: &'a serde_json::Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let _guard = CallbackDrop(self.0.clone());
            std::future::pending::<()>().await;
        })
    }
    fn on_session_update_v2<'a>(
        &'a self,
        update: &'a serde_json::Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        self.on_session_update_v1(update)
    }
    fn handle_request<'a>(
        &'a self,
        _: CancellationToken,
        _: &'a str,
        _: serde_json::Value,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<serde_json::Value, noko_acp::wire::AcpError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            let _guard = CallbackDrop(self.0.clone());
            std::future::pending().await
        })
    }
}

#[tokio::test]
async fn shutdown_drops_pending_updates_and_unlinked_elicitation() {
    use noko_ai_agents::inproc::CancellingClientHandler;
    use std::sync::atomic::Ordering;
    let count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let shutdown = CancellationToken::new();
    let handler =
        CancellingClientHandler::new(Arc::new(PendingCallbacks(count.clone())), shutdown.clone());
    let value = serde_json::Value::Null;
    let first = handler.on_session_update_v1(&value);
    let second = handler.on_session_update_v2(&value);
    let request = handler.handle_request(
        CancellationToken::new(),
        "elicitation/complete",
        value.clone(),
    );
    tokio::pin!(first, second, request);
    tokio::select! { biased; () = &mut first => panic!("unexpected completion"), () = &mut second => panic!("unexpected completion"), _ = &mut request => panic!("unexpected completion"), () = tokio::task::yield_now() => {} }
    shutdown.cancel();
    first.await;
    second.await;
    assert_eq!(request.await.unwrap_err().code, -32800);
    assert_eq!(count.load(Ordering::SeqCst), 3);
}

struct HangingUpdateHandler {
    entered: Arc<tokio::sync::Notify>,
    dropped: Arc<std::sync::atomic::AtomicUsize>,
}
impl ClientHandler for HangingUpdateHandler {
    fn on_session_update_v1<'a>(
        &'a self,
        _: &'a serde_json::Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let _guard = CallbackDrop(self.dropped.clone());
            self.entered.notify_one();
            std::future::pending::<()>().await;
        })
    }
    fn on_session_update_v2<'a>(
        &'a self,
        update: &'a serde_json::Value,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        self.on_session_update_v1(update)
    }
}

#[tokio::test]
async fn host_close_drops_inline_update_callbacks_for_both_versions() {
    use noko_ai_agents::{core::AgentEvent, executor::ScriptedStep};
    use std::sync::atomic::Ordering;
    for version in [1, 2] {
        let entered = Arc::new(tokio::sync::Notify::new());
        let dropped = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let script = ScriptedSession::new(
            vec![ScriptedStep::Event(AgentEvent::TextDelta("hello".into()))],
            TurnResult {
                result_text: "hello".into(),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            },
        );
        let host = Arc::new(Host::new(
            Arc::new(ScriptedExecutor::new(vec![script])),
            Arc::new(HangingUpdateHandler {
                entered: entered.clone(),
                dropped: dropped.clone(),
            }),
            HostOptions {
                env: EnvMap::new(),
                agent_config: AgentConfig {
                    default_vendor: Vendor::Codex,
                    default_config: config(),
                    permission_cancel_grace: Duration::from_millis(30),
                    allowed_tool_kinds: Default::default(),
                },
                pipe_capacity: 32,
                clock: Arc::new(SystemClock),
                decorator: None,
            },
        ));
        let cancel = CancellationToken::new();
        host.client()
            .negotiate(&cancel, json!({"protocolVersion":version}), None)
            .await
            .unwrap();
        let session = host
            .client()
            .connection()
            .call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp", "mcpServers":[]}),
            )
            .await
            .unwrap();
        let session_id = session["sessionId"].as_str().unwrap().to_owned();
        let client_host = host.clone();
        let prompt = tokio::spawn(async move {
            client_host
                .client()
                .connection()
                .call(
                    &CancellationToken::new(),
                    "session/prompt",
                    json!({"sessionId":session_id,"prompt":[{"type":"text","text":"hello"}]}),
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), entered.notified())
            .await
            .expect("update callback did not start");
        tokio::time::timeout(Duration::from_secs(2), host.close(Duration::from_secs(1)))
            .await
            .expect("host close hung")
            .unwrap();
        assert_eq!(dropped.load(Ordering::SeqCst), 1);
        let _ = tokio::time::timeout(Duration::from_secs(2), prompt)
            .await
            .expect("client request did not exit")
            .unwrap();
    }
}

#[tokio::test]
async fn v2_validates_mcp_and_set_config_option() {
    use noko_ai_agents::core::Effort;
    let script = ScriptedSession::new(
        vec![],
        TurnResult {
            result_text: "done".into(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end_turn".into(),
        },
    );
    let mut default_config = config();
    default_config.effort = Some(Effort::Low);
    let host = Host::new(
        Arc::new(ScriptedExecutor::new(vec![script])),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config,
                permission_cancel_grace: Duration::from_millis(30),
                allowed_tool_kinds: Default::default(),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    );
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    for params in [
        json!({"mcpServers":[]}),
        json!({"cwd":"relative","mcpServers":[]}),
    ] {
        let err = host
            .client()
            .connection()
            .call(&cancel, "session/new", params)
            .await
            .unwrap_err();
        assert_eq!(err.code, -32602);
    }
    let invalid = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[{"name":"bad","type":"stdio","command":"relative"}]}),
        )
        .await
        .unwrap_err();
    assert_eq!(invalid.code, -32602);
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
    let changed = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/set_config_option",
            json!({"sessionId":id,"configId":"effort","value":{"type":"select","value":"high"}}),
        )
        .await
        .unwrap();
    assert_eq!(changed["configOptions"][0]["currentValue"]["value"], "high");
    let request =
        json!({"sessionId":id,"prompt":[{"type":"text","text":"test"}],"idempotencyKey":"same"});
    let first = host
        .client()
        .connection()
        .call(&cancel, "session/prompt", request.clone())
        .await
        .unwrap();
    let repeated = host
        .client()
        .connection()
        .call(&cancel, "session/prompt", request)
        .await
        .unwrap();
    assert_eq!(first["messageId"], repeated["messageId"]);
    host.close(Duration::from_secs(2)).await.unwrap();
}
