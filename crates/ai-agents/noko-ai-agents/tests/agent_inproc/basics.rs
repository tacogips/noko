use super::*;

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
    assert_eq!(response.unwrap(), json!({}));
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
        host.close(Duration::from_secs(2)).await,
        Err(AgentError::Codex(CodexError::HomeKept {
            reason: HomeKeptReason::WriteFailed,
            ..
        }))
    ));
}

pub(super) struct EmptyConnHandler;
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

pub(super) fn permission_prompt() -> noko_ai_agents::core::PermissionPrompt {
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
        allowed_tool_kinds: ["read".to_owned()].into_iter().collect(),
    };
    let first = bridge("one");
    let second = bridge("two");
    assert!(first.allows_tool_kind("read"));
    assert!(!first.allows_tool_kind("edit"));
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
