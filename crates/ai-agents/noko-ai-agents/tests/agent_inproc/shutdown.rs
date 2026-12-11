use super::{basics::permission_prompt, callbacks::CallbackDrop, *};

#[tokio::test]
async fn zero_budget_close_polls_client_connection_and_is_idempotent() {
    let host = host();
    let first = host.close(Duration::ZERO).await;
    let second = host.close(Duration::ZERO).await;
    assert_eq!(first.is_ok(), second.is_ok());
    let response = host
        .client()
        .connection()
        .call(
            &CancellationToken::new(),
            "initialize",
            json!({"protocolVersion":1}),
        )
        .await;
    assert!(response.is_err(), "connection remained open after close");
}

struct HangingPermissionHandler {
    entered: Arc<tokio::sync::Notify>,
    dropped: Arc<std::sync::atomic::AtomicUsize>,
}
impl ClientHandler for HangingPermissionHandler {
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
            let _guard = CallbackDrop(self.dropped.clone());
            self.entered.notify_one();
            std::future::pending().await
        })
    }
}

#[tokio::test]
async fn host_close_drops_permission_callback_and_preserves_home_kept() {
    use noko_ai_agents::executor::ScriptedStep;
    use std::sync::atomic::Ordering;
    let entered = Arc::new(tokio::sync::Notify::new());
    let dropped = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let mut script = ScriptedSession::new(
        vec![ScriptedStep::Permission(permission_prompt())],
        TurnResult {
            result_text: String::new(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end_turn".into(),
        },
    );
    script.close_error = Some(AgentError::Codex(CodexError::HomeKept {
        dir: "/tmp/isolated-home".into(),
        reason: HomeKeptReason::WriteFailed,
    }));
    let mut default_config = config();
    default_config.permissions = PermissionMode::Ask;
    let host = Arc::new(Host::new(
        Arc::new(ScriptedExecutor::new(vec![script])),
        Arc::new(HangingPermissionHandler {
            entered: entered.clone(),
            dropped: dropped.clone(),
        }),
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
    ));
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
    let session_id = session["sessionId"].as_str().unwrap().to_owned();
    let client_host = host.clone();
    let prompt = tokio::spawn(async move {
        client_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":session_id,"prompt":[{"type":"text","text":"test"}]}),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(2), entered.notified())
        .await
        .expect("permission callback did not start");
    let result = tokio::time::timeout(Duration::from_secs(2), host.close(Duration::from_secs(1)))
        .await
        .expect("host close hung");
    assert!(matches!(
        result,
        Err(AgentError::Codex(CodexError::HomeKept {
            reason: HomeKeptReason::WriteFailed,
            ..
        }))
    ));
    assert_eq!(dropped.load(Ordering::SeqCst), 1);
    let _ = tokio::time::timeout(Duration::from_secs(2), prompt)
        .await
        .expect("client request did not exit")
        .unwrap();
}

struct InjectDecorator {
    frames: Arc<tokio::sync::Mutex<tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>>>,
}
struct InjectTransport {
    inner: Arc<dyn noko_acp::transport::Transport>,
    frames: Arc<tokio::sync::Mutex<tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>>>,
}
impl noko_acp::transport::TransportDecorator for InjectDecorator {
    fn wrap_client_transport(
        &self,
        inner: Arc<dyn noko_acp::transport::Transport>,
    ) -> Arc<dyn noko_acp::transport::Transport> {
        Arc::new(InjectTransport {
            inner,
            frames: self.frames.clone(),
        })
    }
}
impl noko_acp::transport::Transport for InjectTransport {
    fn read_line(&self) -> noko_acp::transport::TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let mut frames = self.frames.lock().await;
            tokio::select! { frame = frames.recv() => Ok(frame), line = self.inner.read_line() => line }
        })
    }
    fn write_line<'a>(&'a self, line: &'a [u8]) -> noko_acp::transport::TransportFuture<'a, ()> {
        self.inner.write_line(line)
    }
    fn close(&self) -> noko_acp::transport::TransportFuture<'_, ()> {
        self.inner.close()
    }
}

#[tokio::test]
async fn host_close_drops_enabled_elicitation_callback() {
    use std::sync::atomic::Ordering;
    let (send, recv) = tokio::sync::mpsc::unbounded_channel();
    let entered = Arc::new(tokio::sync::Notify::new());
    let dropped = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let host = Host::new(
        Arc::new(ScriptedExecutor::default()),
        Arc::new(HangingPermissionHandler {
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
            decorator: Some(Arc::new(InjectDecorator {
                frames: Arc::new(tokio::sync::Mutex::new(recv)),
            })),
        },
    );
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(
            &cancel,
            json!({"protocolVersion":2,"clientCapabilities":{"elicitation":true}}),
            None,
        )
        .await
        .unwrap();
    send.send(serde_json::to_vec(&json!({"jsonrpc":"2.0","method":"elicitation/complete","params":{"elicitationId":"e"}})).unwrap()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), entered.notified())
        .await
        .expect("elicitation callback did not start");
    tokio::time::timeout(Duration::from_secs(2), host.close(Duration::from_secs(1)))
        .await
        .expect("host close hung")
        .unwrap();
    assert_eq!(dropped.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn home_kept_precedes_zero_budget_timeout() {
    let mut session = ScriptedSession::new(
        vec![],
        TurnResult {
            result_text: String::new(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end_turn".into(),
        },
    );
    session.close_error = Some(AgentError::Codex(CodexError::HomeKept {
        dir: "/tmp/isolated-home".into(),
        reason: HomeKeptReason::WriteFailed,
    }));
    let host = Host::new(
        Arc::new(ScriptedExecutor::new(vec![session])),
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
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":1}), None)
        .await
        .unwrap();
    host.client()
        .connection()
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp", "mcpServers":[]}),
        )
        .await
        .unwrap();
    assert!(matches!(
        host.close(Duration::ZERO).await,
        Err(AgentError::Codex(CodexError::HomeKept {
            reason: HomeKeptReason::WriteFailed,
            ..
        }))
    ));
}
