use std::{sync::Arc, time::Duration};

use noko_acp::client::ClientHandler;
use noko_ai_agents::{
    agent::AgentConfig,
    core::{
        AgentError, AuthCoordinationPolicy, ChildEnvironment, CodexError, EnvMap, HomeKeptReason,
        PermissionMode, RetryPolicy, SessionConfig, TurnResult, Vendor,
    },
    executor::{ScriptedExecutor, ScriptedSession},
    inproc::{Host, HostOptions},
};
use noko_clock::SystemClock;
use serde_json::json;
use tokio_util::sync::CancellationToken;

struct Handler;
impl ClientHandler for Handler {}

fn config() -> SessionConfig {
    SessionConfig {
        vendor: Vendor::Codex,
        protocol_version: "1.0".into(),
        model: None,
        system_prompt: None,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env: EnvMap::new(),
        extra_env: ChildEnvironment::new(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::None,
        mcp_servers: vec![],
        vendor_session_id: None,
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: AuthCoordinationPolicy::default(),
    }
}

fn host() -> Host {
    Host::new(
        Arc::new(ScriptedExecutor::default()),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: config(),
                permission_cancel_grace: Duration::from_millis(250),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    )
}

#[tokio::test]
async fn v1_advertises_and_routes_session_list() {
    let host = host();
    let cancel = CancellationToken::new();
    let initialized = host
        .client()
        .negotiate(&cancel, json!({"protocolVersion":1}), None)
        .await
        .unwrap();
    let capability = &initialized["agentCapabilities"]["sessionCapabilities"]["list"];
    assert!(!capability.is_null() && capability != &json!(false));
    let response = host
        .client()
        .connection()
        .call(&cancel, "session/list", json!({}))
        .await;
    assert!(response.is_ok(), "session/list rejected: {response:?}");
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn v2_advertises_session_delete() {
    let host = host();
    let cancel = CancellationToken::new();
    let initialized = host
        .client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let capability = &initialized["agentCapabilities"]["session"]["delete"];
    assert!(!capability.is_null() && capability != &json!(false));
    let response = host
        .client()
        .connection()
        .call(&cancel, "session/delete", json!({"sessionId":"missing"}))
        .await;
    assert_ne!(
        response.unwrap_err().code,
        -32601,
        "router must admit delete"
    );
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn close_preserves_home_kept_error() {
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
        host.close(Duration::from_secs(2)).await,
        Err(AgentError::Codex(CodexError::HomeKept {
            reason: HomeKeptReason::WriteFailed,
            ..
        }))
    ));
}

struct EmptyConnHandler;
impl noko_acp::conn::ConnHandler for EmptyConnHandler {
    fn on_request<'a>(
        &'a self,
        _: &'a noko_acp::wire::RequestId,
        _: &'a str,
        _: serde_json::Value,
        _: CancellationToken,
    ) -> noko_acp::conn::AdmissionFuture<'a> {
        Box::pin(async { noko_acp::conn::Disposition::Unhandled })
    }
    fn on_notify<'a>(
        &'a self,
        _: &'a str,
        _: serde_json::Value,
    ) -> noko_acp::conn::NotificationFuture<'a> {
        Box::pin(async {})
    }
}

fn permission_prompt() -> noko_ai_agents::core::PermissionPrompt {
    use noko_ai_agents::core::{PermissionOption, PermissionOptionKind, PermissionPrompt};
    PermissionPrompt {
        tool_call_id: "tool".into(),
        title: "allow?".into(),
        kind: None,
        raw_input: None,
        options: vec![PermissionOption {
            id: "yes".into(),
            name: "Allow".into(),
            kind: PermissionOptionKind::AllowOnce,
        }],
    }
}

#[tokio::test]
async fn overlapping_permissions_leave_at_most_one_silent_request() {
    use noko_acp::{
        conn::Conn,
        transport::{Transport, new_memory_pipe},
        wire::Dialect,
    };
    use noko_ai_agents::{
        agent::{ConnState, PermissionBridge},
        core::PermissionDecision,
        executor::ClientHandle,
    };
    use std::sync::atomic::Ordering;
    let (ours, peer) = new_memory_pipe(32);
    let conn = Conn::new(
        Arc::new(ours),
        Dialect::acp(),
        Arc::new(EmptyConnHandler),
        None,
    );
    let state = ConnState::new(conn.clone());
    let bridge = |id: &str| PermissionBridge {
        state: state.clone(),
        session_id: id.into(),
        mode: PermissionMode::Ask,
        v2: false,
        clock: Arc::new(SystemClock),
        cancel_grace: Duration::from_millis(30),
    };
    let first = bridge("one");
    let second = bridge("two");
    let first_cancel = CancellationToken::new();
    let second_cancel = CancellationToken::new();
    let first_future = first.request_permission(first_cancel.clone(), permission_prompt());
    tokio::pin!(first_future);
    let first_line = tokio::select! { line = peer.read_line() => line.unwrap().unwrap(), decision = &mut first_future => panic!("unexpected decision: {decision:?}") };
    let first_json: serde_json::Value = serde_json::from_slice(&first_line).unwrap();
    assert_eq!(first_json["method"], "session/request_permission");
    let second_future = second.request_permission(second_cancel.clone(), permission_prompt());
    tokio::pin!(second_future);
    tokio::select! { decision = &mut second_future => panic!("unexpected decision: {decision:?}"), result = tokio::time::timeout(Duration::from_millis(20), peer.read_line()) => assert!(result.is_err()) }
    second_cancel.cancel();
    assert_eq!(second_future.await, PermissionDecision::Cancelled);
    first_cancel.cancel();
    assert_eq!(first_future.await, PermissionDecision::Cancelled);
    assert!(state.permission_abandoned.load(Ordering::Acquire));
    let third = bridge("three");
    assert_eq!(
        third
            .request_permission(CancellationToken::new(), permission_prompt())
            .await,
        PermissionDecision::Cancelled
    );
    let cancel_line = tokio::time::timeout(Duration::from_secs(1), peer.read_line())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let cancel_json: serde_json::Value = serde_json::from_slice(&cancel_line).unwrap();
    assert_eq!(cancel_json["method"], "$/cancel_request");
    assert!(
        tokio::time::timeout(Duration::from_millis(20), peer.read_line())
            .await
            .is_err()
    );
    conn.close().await;
}

struct CallbackDrop(Arc<std::sync::atomic::AtomicUsize>);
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

#[tokio::test]
async fn v2_held_prompts_settle_in_fifo_order() {
    use noko_ai_agents::executor::ScriptedStep;
    let script = ScriptedSession::new(
        vec![ScriptedStep::Delay(Duration::from_millis(250))],
        TurnResult {
            result_text: "done".into(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end_turn".into(),
        },
    );
    let host = Arc::new(Host::new(
        Arc::new(ScriptedExecutor::new(vec![script])),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: config(),
                permission_cancel_grace: Duration::from_millis(30),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    ));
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
    let first = host
        .client()
        .connection()
        .call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":"one","idempotencyKey":"one"}),
        )
        .await
        .unwrap();
    let second_host = host.clone();
    let second_id = id.clone();
    let mut second = tokio::spawn(async move {
        second_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":second_id,"prompt":"two","idempotencyKey":"two"}),
            )
            .await
    });
    assert!(
        tokio::time::timeout(Duration::from_millis(30), &mut second)
            .await
            .is_err()
    );
    let third_host = host.clone();
    let mut third = tokio::spawn(async move {
        third_host
            .client()
            .connection()
            .call(
                &CancellationToken::new(),
                "session/prompt",
                json!({"sessionId":id,"prompt":"three","idempotencyKey":"three"}),
            )
            .await
    });
    assert!(
        tokio::time::timeout(Duration::from_millis(30), &mut third)
            .await
            .is_err()
    );
    let second = tokio::time::timeout(Duration::from_secs(2), second)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let third = tokio::time::timeout(Duration::from_secs(2), third)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(first["messageId"], "m0");
    assert_eq!(second["messageId"], "m1");
    assert_eq!(third["messageId"], "m2");
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn stream_bridge_scopes_deduplicates_and_gates_usage() {
    use noko_acp::{
        conn::Conn,
        transport::{Transport, new_memory_pipe},
        wire::Dialect,
    };
    use noko_ai_agents::{
        agent::StreamBridge,
        core::{AgentEvent, PlanEntry, Usage},
        executor::EventSink,
    };
    let (ours, peer) = new_memory_pipe(32);
    let conn = Conn::new(
        Arc::new(ours),
        Dialect::acp(),
        Arc::new(EmptyConnHandler),
        None,
    );
    let bridge = StreamBridge::new(conn.clone(), "s".into(), 4).with_version(true);
    bridge
        .emit(AgentEvent::TextDelta("hel".into()))
        .await
        .unwrap();
    bridge
        .emit(AgentEvent::ResponseSnapshot("hello".into()))
        .await
        .unwrap();
    let tool = |status: &str| AgentEvent::ToolCall {
        id: "call".into(),
        title: "tool".into(),
        kind: None,
        status: Some(status.into()),
        location: None,
        input: None,
        output: None,
    };
    bridge.emit(tool("in_progress")).await.unwrap();
    bridge.emit(tool("pending")).await.unwrap();
    bridge
        .emit(AgentEvent::Plan(vec![PlanEntry {
            content: "step".into(),
            priority: "normal".into(),
            status: "pending".into(),
        }]))
        .await
        .unwrap();
    bridge.settle(false).await.unwrap();
    bridge.emit(tool("pending")).await.unwrap();
    bridge.settle(true).await.unwrap();
    bridge
        .emit(AgentEvent::Usage(Usage {
            context_used: Some(5),
            ..Usage::default()
        }))
        .await
        .unwrap();
    bridge
        .emit(AgentEvent::Usage(Usage {
            context_used: Some(5),
            context_window: Some(10),
            ..Usage::default()
        }))
        .await
        .unwrap();
    let mut updates = Vec::new();
    for _ in 0..7 {
        let line = tokio::time::timeout(Duration::from_secs(1), peer.read_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let frame: serde_json::Value = serde_json::from_slice(&line).unwrap();
        updates.push(frame["params"]["update"].clone());
    }
    assert_eq!(updates[0]["content"]["text"], "hel");
    assert_eq!(updates[1]["content"]["text"], "lo");
    assert_eq!(updates[2]["toolCallId"], "t4-call");
    assert_eq!(updates[3]["status"], "in_progress");
    assert_eq!(updates[4]["planId"], "t4-plan");
    assert_eq!(updates[4]["entries"][0]["id"], "t4-0");
    assert_eq!(updates[5]["toolCallId"], "t4-call");
    assert_eq!(updates[5]["status"], "failed");
    assert_eq!(updates[6]["sessionUpdate"], "usage_update");
    assert_eq!(updates[6]["used"], 5);
    assert_eq!(updates[6]["size"], 10);
    assert!(
        tokio::time::timeout(Duration::from_millis(20), peer.read_line())
            .await
            .is_err()
    );
    conn.close().await;
}
