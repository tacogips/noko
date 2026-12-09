use super::*;

fn scripted_host(count: usize) -> Host {
    let sessions = (0..count)
        .map(|_| {
            ScriptedSession::new(
                vec![],
                TurnResult {
                    result_text: String::new(),
                    vendor_session_id: None,
                    usage: None,
                    stop_reason: "end_turn".into(),
                },
            )
        })
        .collect();
    Host::new(
        Arc::new(ScriptedExecutor::new(sessions)),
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
async fn close_delete_are_idempotent_and_resume_preserves_identity() {
    for version in [1, 2] {
        let host = scripted_host(2);
        let cancel = CancellationToken::new();
        host.client()
            .negotiate(&cancel, json!({"protocolVersion":version}), None)
            .await
            .unwrap();
        let conn = host.client().connection();
        let session = conn
            .call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp", "mcpServers":[]}),
            )
            .await
            .unwrap();
        let id = session["sessionId"].as_str().unwrap();
        for session_id in ["unknown", id, id] {
            assert_eq!(
                conn.call(&cancel, "session/close", json!({"sessionId":session_id}))
                    .await
                    .unwrap(),
                json!({})
            );
        }
        let listed = conn.call(&cancel, "session/list", json!({})).await.unwrap();
        assert!(
            listed["sessions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|s| s["sessionId"] == id)
        );
        let resumed = conn
            .call(&cancel, "session/resume", json!({"sessionId":id}))
            .await
            .unwrap();
        assert_eq!(resumed["sessionId"], id);
        for session_id in [id, id, "unknown"] {
            assert_eq!(
                conn.call(&cancel, "session/delete", json!({"sessionId":session_id}))
                    .await
                    .unwrap(),
                json!({})
            );
        }
        let listed = conn.call(&cancel, "session/list", json!({})).await.unwrap();
        assert!(
            !listed["sessions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|s| s["sessionId"] == id)
        );
        assert_eq!(
            conn.call(&cancel, "session/resume", json!({"sessionId":id}))
                .await
                .unwrap_err()
                .code,
            -32002
        );
        host.close(Duration::from_secs(2)).await.unwrap();
    }
}

#[tokio::test]
async fn list_filters_and_paginates_with_opaque_cursor() {
    let host = scripted_host(53);
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let conn = host.client().connection();
    for index in 0..53 {
        let cwd = if index < 52 { "/tmp/a" } else { "/tmp/b" };
        conn.call(&cancel, "session/new", json!({"cwd":cwd,"mcpServers":[]}))
            .await
            .unwrap();
    }
    assert_eq!(
        conn.call(&cancel, "session/list", json!({"cursor":"invalid"}))
            .await
            .unwrap_err()
            .code,
        -32602
    );
    let first = conn
        .call(&cancel, "session/list", json!({"cwd":"/tmp/a"}))
        .await
        .unwrap();
    let first_items = first["sessions"].as_array().unwrap();
    assert_eq!(first_items.len(), 50);
    let cursor = first["nextCursor"].as_str().unwrap();
    let second = conn
        .call(
            &cancel,
            "session/list",
            json!({"cwd":"/tmp/a","cursor":cursor}),
        )
        .await
        .unwrap();
    let second_items = second["sessions"].as_array().unwrap();
    assert_eq!(second_items.len(), 2);
    let ids: std::collections::HashSet<_> = first_items
        .iter()
        .chain(second_items)
        .map(|s| s["sessionId"].as_str().unwrap())
        .collect();
    assert_eq!(ids.len(), 52);
    let other = conn
        .call(&cancel, "session/list", json!({"cwd":"/tmp/b"}))
        .await
        .unwrap();
    assert_eq!(other["sessions"].as_array().unwrap().len(), 1);
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn resume_rejects_unsupported_replay_type() {
    let host = scripted_host(1);
    let cancel = CancellationToken::new();
    host.client()
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let conn = host.client().connection();
    let session = conn
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    assert_eq!(
        conn.call(
            &cancel,
            "session/resume",
            json!({"sessionId":session["sessionId"],"replayFrom":{"type":"other"}})
        )
        .await
        .unwrap_err()
        .code,
        -32602
    );
    host.close(Duration::from_secs(2)).await.unwrap();
}

#[tokio::test]
async fn resume_from_start_replays_history_before_state_and_info() {
    use noko_ai_agents::{core::AgentEvent, executor::ScriptedStep};
    let script = ScriptedSession::new(
        vec![ScriptedStep::Event(AgentEvent::TextDelta(
            "retained".into(),
        ))],
        TurnResult {
            result_text: "retained".into(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end_turn".into(),
        },
    );
    let host = Host::new(
        Arc::new(ScriptedExecutor::new(vec![script])),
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
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let conn = host.client().connection();
    let session = conn
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap();
    let mut original = host.client().updates().subscribe(id).await;
    conn.call(
        &cancel,
        "session/prompt",
        json!({"sessionId":id,"prompt":"hello"}),
    )
    .await
    .unwrap();
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(2), original.recv())
            .await
            .unwrap()
            .unwrap();
        if frame["update"]["state"] == "idle" {
            break;
        }
    }
    let mut replay = host.client().updates().subscribe(id).await;
    let result = conn
        .call(
            &cancel,
            "session/resume",
            json!({"sessionId":id,"replayFrom":{"type":"start"}}),
        )
        .await
        .unwrap();
    assert_eq!(result["sessionId"], id);
    let mut updates = Vec::new();
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(2), replay.recv())
            .await
            .unwrap()
            .unwrap();
        let update = frame["update"].clone();
        let done = update["sessionUpdate"] == "session_info_update";
        updates.push(update);
        if done {
            break;
        }
    }
    let message = updates
        .iter()
        .position(|u| u.to_string().contains("retained"))
        .unwrap();
    let replay_complete = updates
        .iter()
        .position(|u| u["sessionUpdate"] == "replay_complete")
        .unwrap();
    let state = updates
        .iter()
        .position(|u| u["sessionUpdate"] == "state_update")
        .unwrap();
    let info = updates
        .iter()
        .position(|u| u["sessionUpdate"] == "session_info_update")
        .unwrap();
    assert!(message < replay_complete && replay_complete < state && state < info);
    host.close(Duration::from_secs(2)).await.unwrap();
}

struct ReplayExecutor;
struct ReplaySession;
impl noko_ai_agents::executor::Executor for ReplayExecutor {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn noko_ai_agents::executor::ClientHandle>,
    ) -> noko_ai_agents::executor::BoxFuture<
        '_,
        Result<Box<dyn noko_ai_agents::executor::Session>, AgentError>,
    > {
        Box::pin(async {
            Ok(Box::new(ReplaySession) as Box<dyn noko_ai_agents::executor::Session>)
        })
    }
}
impl noko_ai_agents::executor::Session for ReplaySession {
    fn prompt<'a>(
        &'a mut self,
        _: CancellationToken,
        input: noko_ai_agents::core::TurnInput,
        sink: &'a dyn noko_ai_agents::executor::EventSink,
    ) -> noko_ai_agents::executor::BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            sink.emit(noko_ai_agents::core::AgentEvent::ThinkingDelta(format!(
                "{} thought",
                input.prompt
            )))
            .await?;
            sink.emit(noko_ai_agents::core::AgentEvent::TextDelta(
                input.prompt.clone(),
            ))
            .await?;
            sink.emit(noko_ai_agents::core::AgentEvent::TextDelta(
                " response".into(),
            ))
            .await?;
            Ok(TurnResult {
                result_text: format!("{} response", input.prompt),
                vendor_session_id: None,
                usage: None,
                stop_reason: "end_turn".into(),
            })
        })
    }
    fn interrupt(&mut self) -> noko_ai_agents::executor::BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        None
    }
    fn close(&mut self) -> noko_ai_agents::executor::BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn replay_keeps_distinct_whole_messages_across_turns() {
    let host = Host::new(
        Arc::new(ReplayExecutor),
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
        .negotiate(&cancel, json!({"protocolVersion":2}), None)
        .await
        .unwrap();
    let conn = host.client().connection();
    let session = conn
        .call(
            &cancel,
            "session/new",
            json!({"cwd":"/tmp","mcpServers":[]}),
        )
        .await
        .unwrap();
    let id = session["sessionId"].as_str().unwrap();
    let mut live = host.client().updates().subscribe(id).await;
    for prompt in ["first", "second"] {
        conn.call(
            &cancel,
            "session/prompt",
            json!({"sessionId":id,"prompt":prompt}),
        )
        .await
        .unwrap();
        loop {
            let frame = tokio::time::timeout(Duration::from_secs(2), live.recv())
                .await
                .unwrap()
                .unwrap();
            if frame["update"]["state"] == "idle" {
                break;
            }
        }
        if prompt == "first" {
            conn.call(&cancel, "session/close", json!({"sessionId":id}))
                .await
                .unwrap();
            conn.call(&cancel, "session/resume", json!({"sessionId":id}))
                .await
                .unwrap();
            loop {
                let frame = tokio::time::timeout(Duration::from_secs(2), live.recv())
                    .await
                    .unwrap()
                    .unwrap();
                if frame["update"]["sessionUpdate"] == "session_info_update" {
                    break;
                }
            }
        }
    }
    let mut replay = host.client().updates().subscribe(id).await;
    conn.call(
        &cancel,
        "session/resume",
        json!({"sessionId":id,"replayFrom":{"type":"start"}}),
    )
    .await
    .unwrap();
    let mut messages = Vec::new();
    let mut thoughts = Vec::new();
    let mut users = Vec::new();
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(2), replay.recv())
            .await
            .unwrap()
            .unwrap();
        let update = &frame["update"];
        if update["sessionUpdate"] == "agent_message" {
            messages.push(update.clone());
        }
        if update["sessionUpdate"] == "agent_thought" {
            thoughts.push(update.clone());
        }
        if update["sessionUpdate"] == "user_message" {
            users.push(update.clone());
        }
        if update["sessionUpdate"] == "replay_complete" {
            break;
        }
    }
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0]["content"][0]["text"], "first response");
    assert_eq!(messages[1]["content"][0]["text"], "second response");
    let first_id = messages[0]["messageId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap();
    let second_id = messages[1]["messageId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap();
    assert_ne!(first_id, second_id);
    assert_eq!(users.len(), 2);
    let first_user_id = users[0]["messageId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap();
    let second_user_id = users[1]["messageId"]
        .as_str()
        .filter(|s| !s.is_empty())
        .unwrap();
    assert_ne!(first_user_id, second_user_id);
    assert_eq!(thoughts.len(), 2);
    assert_eq!(thoughts[0]["content"][0]["text"], "first thought");
    assert_eq!(thoughts[1]["content"][0]["text"], "second thought");
    assert_ne!(thoughts[0]["messageId"], thoughts[1]["messageId"]);
    host.close(Duration::from_secs(2)).await.unwrap();
}

struct RecordingExecutor(Arc<std::sync::Mutex<Vec<Option<String>>>>);
struct RecordingSession {
    opened_id: Option<String>,
}
impl noko_ai_agents::executor::Executor for RecordingExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        _: Arc<dyn noko_ai_agents::executor::ClientHandle>,
    ) -> noko_ai_agents::executor::BoxFuture<
        '_,
        Result<Box<dyn noko_ai_agents::executor::Session>, AgentError>,
    > {
        let mut recorded = self.0.lock().unwrap();
        recorded.push(config.vendor_session_id);
        let opened_id = (recorded.len() == 1).then(|| "opened-thread".to_owned());
        Box::pin(async move {
            Ok(Box::new(RecordingSession { opened_id })
                as Box<dyn noko_ai_agents::executor::Session>)
        })
    }
}
impl noko_ai_agents::executor::Session for RecordingSession {
    fn prompt<'a>(
        &'a mut self,
        _: CancellationToken,
        input: noko_ai_agents::core::TurnInput,
        _: &'a dyn noko_ai_agents::executor::EventSink,
    ) -> noko_ai_agents::executor::BoxFuture<'a, Result<TurnResult, AgentError>> {
        Box::pin(async move {
            let cancelled = input.prompt == "cancelled";
            Ok(TurnResult {
                result_text: String::new(),
                vendor_session_id: Some(
                    if cancelled {
                        "bad-thread"
                    } else {
                        "vendor-thread-1"
                    }
                    .to_owned(),
                ),
                usage: None,
                stop_reason: if cancelled { "cancelled" } else { "end_turn" }.to_owned(),
            })
        })
    }
    fn interrupt(&mut self) -> noko_ai_agents::executor::BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
    fn vendor_session_id(&self) -> Option<&str> {
        self.opened_id.as_deref()
    }
    fn close(&mut self) -> noko_ai_agents::executor::BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn resume_reuses_vendor_id_from_open_and_successful_turn_only() {
    for version in [1, 2] {
        let recorded = Arc::new(std::sync::Mutex::new(Vec::new()));
        let host = Host::new(
            Arc::new(RecordingExecutor(recorded.clone())),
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
            .negotiate(&cancel, json!({"protocolVersion":version}), None)
            .await
            .unwrap();
        let conn = host.client().connection();
        let session = conn
            .call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp","mcpServers":[]}),
            )
            .await
            .unwrap();
        let id = session["sessionId"].as_str().unwrap();
        conn.call(&cancel, "session/close", json!({"sessionId":id}))
            .await
            .unwrap();
        conn.call(&cancel, "session/resume", json!({"sessionId":id}))
            .await
            .unwrap();
        let mut updates = host.client().updates().subscribe(id).await;
        for prompt in ["success", "cancelled"] {
            conn.call(
                &cancel,
                "session/prompt",
                json!({"sessionId":id,"prompt":prompt}),
            )
            .await
            .unwrap();
            if version == 2 {
                loop {
                    let frame = tokio::time::timeout(Duration::from_secs(2), updates.recv())
                        .await
                        .unwrap()
                        .unwrap();
                    if frame["update"]["state"] == "idle" {
                        break;
                    }
                }
            }
            conn.call(&cancel, "session/close", json!({"sessionId":id}))
                .await
                .unwrap();
            conn.call(&cancel, "session/resume", json!({"sessionId":id}))
                .await
                .unwrap();
            if version == 2 {
                loop {
                    let frame = tokio::time::timeout(Duration::from_secs(2), updates.recv())
                        .await
                        .unwrap()
                        .unwrap();
                    if frame["update"]["sessionUpdate"] == "session_info_update" {
                        break;
                    }
                }
            }
        }
        assert_eq!(
            *recorded.lock().unwrap(),
            vec![
                None,
                Some("opened-thread".into()),
                Some("vendor-thread-1".into()),
                Some("vendor-thread-1".into())
            ]
        );
        host.close(Duration::from_secs(2)).await.unwrap();
    }
}

#[tokio::test]
async fn new_session_reads_vendor_id_from_the_negotiated_metadata_key_only() {
    for (version, key, other) in [
        (1, "noko", "io.github.tacogips/noko"),
        (2, "io.github.tacogips/noko", "noko"),
    ] {
        let recorded = Arc::new(std::sync::Mutex::new(Vec::new()));
        let host = Host::new(
            Arc::new(RecordingExecutor(recorded.clone())),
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
            .negotiate(&cancel, json!({"protocolVersion":version}), None)
            .await
            .unwrap();
        let conn = host.client().connection();
        for name in [
            "agentGateway",
            "io.github.tacogips/agentGateway",
            other,
            key,
        ] {
            conn.call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp","mcpServers":[],"_meta":{(name):{"vendorSessionId":"saved"}}}),
            )
            .await
            .unwrap();
        }
        assert_eq!(
            *recorded.lock().unwrap(),
            vec![None, None, None, Some("saved".to_owned())],
            "protocol version {version}"
        );
        host.close(Duration::from_secs(2)).await.unwrap();
    }
}

#[tokio::test]
async fn closed_sessions_reject_configuration_until_resumed() {
    for version in [1, 2] {
        let recorded = Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut cfg = config();
        cfg.effort = Some(noko_ai_agents::core::Effort::Low);
        let host = Host::new(
            Arc::new(RecordingExecutor(recorded)),
            Arc::new(Handler),
            HostOptions {
                env: EnvMap::new(),
                agent_config: AgentConfig {
                    default_vendor: Vendor::Codex,
                    default_config: cfg,
                    permission_cancel_grace: Duration::from_millis(250),
                },
                pipe_capacity: 32,
                clock: Arc::new(SystemClock),
                decorator: None,
            },
        );
        let cancel = CancellationToken::new();
        host.client()
            .negotiate(&cancel, json!({"protocolVersion":version}), None)
            .await
            .unwrap();
        let conn = host.client().connection();
        let session = conn
            .call(
                &cancel,
                "session/new",
                json!({"cwd":"/tmp","mcpServers":[]}),
            )
            .await
            .unwrap();
        let id = session["sessionId"].as_str().unwrap();
        conn.call(&cancel, "session/close", json!({"sessionId":id}))
            .await
            .unwrap();
        let mut updates = host.client().updates().subscribe(id).await;
        let option = if version == 1 {
            json!({"sessionId":id,"id":"effort","value":"high"})
        } else {
            json!({"sessionId":id,"configId":"effort","value":{"type":"select","value":"high"}})
        };
        assert_eq!(
            conn.call(&cancel, "session/set_config_option", option.clone())
                .await
                .unwrap_err()
                .code,
            -32002
        );
        if version == 1 {
            assert_eq!(
                conn.call(
                    &cancel,
                    "session/set_model",
                    json!({"sessionId":id,"modelId":"example"})
                )
                .await
                .unwrap_err()
                .code,
                -32002
            );
        } else {
            assert!(
                tokio::time::timeout(Duration::from_millis(100), updates.recv())
                    .await
                    .is_err(),
                "rejected configuration emitted an update"
            );
        }
        conn.call(&cancel, "session/resume", json!({"sessionId":id}))
            .await
            .unwrap();
        conn.call(&cancel, "session/set_config_option", option)
            .await
            .unwrap();
        if version == 1 {
            conn.call(
                &cancel,
                "session/set_model",
                json!({"sessionId":id,"modelId":"example"}),
            )
            .await
            .unwrap();
        }
        host.close(Duration::from_secs(2)).await.unwrap();
    }
}
