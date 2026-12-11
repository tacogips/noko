use super::{basics::EmptyConnHandler, *};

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
                allowed_tool_kinds: Default::default(),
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
    for _ in 0..8 {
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
    assert_eq!(
        updates[6],
        serde_json::json!({"sessionUpdate":"usage_update","used":5})
    );
    assert_eq!(updates[7]["sessionUpdate"], "usage_update");
    assert_eq!(updates[7]["used"], 5);
    assert_eq!(updates[7]["size"], 10);
    assert!(
        tokio::time::timeout(Duration::from_millis(20), peer.read_line())
            .await
            .is_err()
    );
    conn.close().await;
}

#[tokio::test]
async fn usage_update_reports_whichever_fields_exist() {
    use noko_acp::{
        conn::Conn,
        transport::{Transport, new_memory_pipe},
        wire::Dialect,
    };
    use noko_ai_agents::{
        agent::StreamBridge,
        core::{AgentEvent, Usage},
        executor::EventSink,
    };
    let (ours, peer) = new_memory_pipe(32);
    let conn = Conn::new(
        Arc::new(ours),
        Dialect::acp(),
        Arc::new(EmptyConnHandler),
        None,
    );
    let bridge = StreamBridge::new(conn.clone(), "s".into(), 1);
    // An empty record stays silent; the token and cost record is the first frame.
    bridge
        .emit(AgentEvent::Usage(Usage::default()))
        .await
        .unwrap();
    bridge
        .emit(AgentEvent::Usage(Usage {
            input_tokens: Some(3),
            output_tokens: Some(4),
            cached_input_tokens: Some(1),
            cost_usd: Some(0.5),
            ..Usage::default()
        }))
        .await
        .unwrap();
    let line = tokio::time::timeout(Duration::from_secs(1), peer.read_line())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let frame: serde_json::Value = serde_json::from_slice(&line).unwrap();
    assert_eq!(
        frame["params"]["update"],
        serde_json::json!({
            "sessionUpdate": "usage_update",
            "inputTokens": 3,
            "outputTokens": 4,
            "cachedInputTokens": 1,
            "costUsd": 0.5
        })
    );
    conn.close().await;
}

#[tokio::test]
async fn warnings_never_become_message_chunks() {
    use noko_acp::{
        conn::Conn,
        transport::{Transport, new_memory_pipe},
        wire::Dialect,
    };
    use noko_ai_agents::{agent::StreamBridge, core::AgentEvent, executor::EventSink};
    for v2 in [false, true] {
        let (ours, peer) = new_memory_pipe(32);
        let conn = Conn::new(
            Arc::new(ours),
            Dialect::acp(),
            Arc::new(EmptyConnHandler),
            None,
        );
        let bridge = StreamBridge::new(conn.clone(), "s".into(), 1).with_version(v2);
        bridge
            .emit(AgentEvent::Warning("careful".into()))
            .await
            .unwrap();
        let line = tokio::time::timeout(Duration::from_secs(1), peer.read_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let frame: serde_json::Value = serde_json::from_slice(&line).unwrap();
        let expected = if v2 {
            serde_json::json!({"sessionUpdate":"notice","severity":"warning","message":"careful"})
        } else {
            serde_json::json!({"sessionUpdate":"session_info_update","_meta":{"noko/warning":"careful"}})
        };
        assert_eq!(frame["params"]["update"], expected);
        conn.close().await;
    }
}
