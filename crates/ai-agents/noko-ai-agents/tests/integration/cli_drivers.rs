use noko_ai_agents::{core::Effort, driver::cursor::resolve_cursor_effort};
use proptest::prelude::*;

#[test]
fn cursor_effort_examples() {
    for (model, effort, expected) in [
        (
            "claude-sonnet-4-high-fast",
            Effort::Medium,
            "claude-sonnet-4-medium-fast",
        ),
        (
            "claude-sonnet-4-fast",
            Effort::Medium,
            "claude-sonnet-4-fast",
        ),
        ("gpt-5.5-fast", Effort::Medium, "gpt-5.5-medium-fast"),
        ("gpt-5.5", Effort::XHigh, "gpt-5.5-extra-high"),
        ("gpt-5.50", Effort::XHigh, "gpt-5.50-xhigh"),
        ("composer-1", Effort::High, "composer-1"),
        ("single", Effort::High, "single"),
    ] {
        assert_eq!(resolve_cursor_effort(model, effort), expected);
    }
}
proptest! {
    #[test]
    fn cursor_replaces_known_suffix(suffix in prop::sample::select(vec!["none", "low", "medium", "high", "xhigh", "max"])) {
        prop_assert_eq!(resolve_cursor_effort(&format!("model-name-{suffix}-fast"), Effort::High), "model-name-high-fast");
    }
}

#[cfg(unix)]
mod mock_cli {
    use noko_ai_agents::{
        core::*,
        driver::{
            antigravity::AntigravityDriver, claudecode::ClaudeCodeDriver, cursor::CursorDriver,
        },
        executor::*,
    };
    use std::{
        os::unix::fs::PermissionsExt,
        sync::{Arc, Mutex},
    };
    use tokio_util::sync::CancellationToken;

    struct Client;
    impl ClientHandle for Client {
        fn request_permission(
            &self,
            _: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async { PermissionDecision::Cancelled })
        }
    }
    #[derive(Default)]
    struct Sink(Mutex<Vec<AgentEvent>>);
    impl EventSink for Sink {
        fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async move {
                self.0.lock().unwrap().push(event);
                Ok(())
            })
        }
    }
    fn config(vendor: Vendor, executable: String, output: String) -> SessionConfig {
        let mut env = EnvMap::new();
        env.insert("OUT".into(), output);
        SessionConfig {
            vendor,
            protocol_version: "1.0".into(),
            model: Some("model".into()),
            system_prompt: None,
            working_dir: None,
            executable: Some(executable),
            arguments: vec![],
            env,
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
            session_reuse: false,
            retry: RetryPolicy {
                max_attempts: 1,
                initial_delay_ms: 0,
                max_delay_ms: 0,
            },
            cursor_api: None,
            codex_auth_coordination: AuthCoordinationPolicy::default(),
        }
    }
    fn input() -> TurnInput {
        TurnInput {
            prompt: "hello world".into(),
            images: vec![],
            output_schema: None,
            model_override: None,
            effort_override: None,
        }
    }
    #[tokio::test]
    async fn commands_and_resume() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        std::fs::write(&script, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$OUT\"\n/bin/cat >> \"$OUT\"\nprintf '%s\\n' '{\"type\":\"result\",\"event\":\"result\",\"result\":\"ok\",\"session_id\":\"id1\",\"conversation_id\":\"id1\"}'\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        for (vendor, driver) in [
            (
                Vendor::ClaudeCode,
                Box::new(ClaudeCodeDriver) as Box<dyn Executor>,
            ),
            (Vendor::Cursor, Box::new(CursorDriver)),
            (Vendor::Antigravity, Box::new(AntigravityDriver)),
        ] {
            let mut session = driver
                .open_session(
                    config(
                        vendor,
                        script.to_string_lossy().into_owned(),
                        capture.to_string_lossy().into_owned(),
                    ),
                    Arc::new(Client),
                )
                .await
                .unwrap();
            let sink = Sink::default();
            assert_eq!(
                session
                    .prompt(CancellationToken::new(), input(), &sink)
                    .await
                    .unwrap()
                    .result_text,
                "ok"
            );
            assert_eq!(session.vendor_session_id(), Some("id1"));
            session
                .prompt(CancellationToken::new(), input(), &sink)
                .await
                .unwrap();
            let args = std::fs::read_to_string(&capture).unwrap();
            assert!(args.contains("--resume\nid1\n"));
            match vendor {
                Vendor::ClaudeCode => assert!(args.ends_with("hello world")),
                Vendor::Cursor => assert!(args.ends_with("--\nhello world\n")),
                Vendor::Antigravity => assert!(args.ends_with("-p=hello world\n")),
                _ => unreachable!(),
            }
        }
    }
    #[tokio::test]
    async fn failed_turn_never_commits_session_id() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        let write_script = |body: &str| {
            std::fs::write(&script, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        };
        write_script(
            "printf '%s\\n' '{\"type\":\"result\",\"result\":\"ok\",\"session_id\":\"old\"}'",
        );
        let mut session = ClaudeCodeDriver
            .open_session(
                config(
                    Vendor::ClaudeCode,
                    script.to_string_lossy().into_owned(),
                    capture.to_string_lossy().into_owned(),
                ),
                Arc::new(Client),
            )
            .await
            .unwrap();
        let sink = Sink::default();
        session
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        write_script("printf '%s\\n' '{\"type\":\"result\",\"session_id\":\"new\"}'; exit 3");
        assert!(
            session
                .prompt(CancellationToken::new(), input(), &sink)
                .await
                .is_err()
        );
        assert_eq!(session.vendor_session_id(), Some("old"));
        write_script(
            "printf '%s\\n' '{\"type\":\"result\",\"session_id\":\"new\"}'; exec /usr/bin/head -c 16777217 /dev/zero",
        );
        assert!(
            session
                .prompt(CancellationToken::new(), input(), &sink)
                .await
                .is_err()
        );
        assert_eq!(session.vendor_session_id(), Some("old"));
    }
    #[tokio::test]
    async fn parses_claude_and_antigravity_events() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        let title = "X".repeat(160);
        let lines = [
            serde_json::json!({"type":"stream_event","event":{"delta":{"text":"hello"}}}),
            serde_json::json!({"type":"stream_event","event":{"delta":{"thinking":"reason"}}}),
            serde_json::json!({"type":"assistant","parent_tool_use_id":null,"message":{"usage":{"input_tokens":10,"cache_read_input_tokens":20,"cache_creation_input_tokens":5},"content":[{"type":"tool_use","id":"a","name":title,"input":{}},{"type":"tool_use","id":"b","name":"TodoWrite","input":{"todos":[{"content":"do","status":"pending","priority":"high"}]}}]}}),
            serde_json::json!({"type":"assistant","parent_tool_use_id":"nested","message":{"usage":{"input_tokens":999},"content":[]}}),
            serde_json::json!({"type":"result","result":"done","total_cost_usd":0.5,"usage":{"input_tokens":12,"output_tokens":4,"cache_read_input_tokens":3,"cache_creation_input_tokens":2},"modelUsage":{"model":{"contextWindow":200000}}}),
        ];
        let body = lines
            .iter()
            .map(|v| format!("printf '%s\\n' '{}'\n", v))
            .collect::<String>();
        std::fs::write(&script, format!("#!/bin/sh\n{body}")).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut session = ClaudeCodeDriver
            .open_session(
                config(
                    Vendor::ClaudeCode,
                    script.to_string_lossy().into_owned(),
                    capture.to_string_lossy().into_owned(),
                ),
                Arc::new(Client),
            )
            .await
            .unwrap();
        let sink = Sink::default();
        let result = session
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        let usage = result.usage.unwrap();
        assert_eq!(usage.input_tokens, Some(17));
        assert_eq!(usage.cached_input_tokens, Some(3));
        assert_eq!(usage.cost_usd, Some(0.5));
        assert_eq!(usage.context_used, Some(35));
        assert_eq!(usage.context_window, Some(200000));
        {
            let events = sink.0.lock().unwrap();
            assert!(events.contains(&AgentEvent::TextDelta("hello".into())));
            assert!(events.contains(&AgentEvent::ThinkingDelta("reason".into())));
            assert!(events.iter().any(|event| matches!(event, AgentEvent::Usage(u) if u.context_used == Some(35) && u.context_window == Some(200000))));
            assert!(
                !events.iter().any(
                    |event| matches!(event, AgentEvent::Usage(u) if u.context_used == Some(999))
                )
            );
            assert!(events.iter().any(
                |event| matches!(event, AgentEvent::Plan(entries) if entries[0].content == "do")
            ));
            assert!(events.iter().any(|event| matches!(event, AgentEvent::ToolCall { title, .. } if title.chars().count() == 120)));
        }
        let lines = [
            serde_json::json!({"event":"step_update","step_type":"tool","index":2,"status":"DONE","tool_info":{"name":"read","parameters":{"Path":"/tmp/a"}}}),
            serde_json::json!({"event":"result","status":"ERROR","response":"must not appear"}),
        ];
        let body = lines
            .iter()
            .map(|v| format!("printf '%s\\n' '{}'\n", v))
            .collect::<String>();
        std::fs::write(&script, format!("#!/bin/sh\n{body}")).unwrap();
        let mut session = AntigravityDriver
            .open_session(
                config(
                    Vendor::Antigravity,
                    script.to_string_lossy().into_owned(),
                    capture.to_string_lossy().into_owned(),
                ),
                Arc::new(Client),
            )
            .await
            .unwrap();
        let sink = Sink::default();
        session
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        let events = sink.0.lock().unwrap();
        assert!(events.iter().any(|event| matches!(event, AgentEvent::ToolCall { id, status: Some(status), location: Some(location), .. } if id == "step-2" && status == "completed" && location == "/tmp/a")));
        assert!(
            !events
                .iter()
                .any(|event| matches!(event, AgentEvent::ResponseSnapshot(_)))
        );
    }
    #[tokio::test]
    async fn rejects_conflicts_and_unsupported_presets() {
        let mut antigravity = config(Vendor::Antigravity, String::new(), String::new());
        antigravity.executable = None;
        antigravity
            .env
            .insert("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE".into(), "a".into());
        antigravity
            .env
            .insert("RIELA_ANTIGRAVITY_AGENT_EXECUTABLE".into(), "b".into());
        assert!(matches!(
            AntigravityDriver
                .open_session(antigravity, Arc::new(Client))
                .await,
            Err(AgentError::EnvConflict { .. })
        ));
        for preset in [ToolPolicyPreset::NoTools, ToolPolicyPreset::WebSearch] {
            let mut cursor = config(Vendor::Cursor, "unused".into(), String::new());
            cursor.tool_policy_preset = Some(preset);
            assert!(matches!(
                CursorDriver.open_session(cursor, Arc::new(Client)).await,
                Err(AgentError::InvalidParams(_))
            ));
        }
    }
    #[tokio::test]
    async fn cursor_stream_events() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        let lines = [
            serde_json::json!({"subtype":"delta","text":"part"}),
            serde_json::json!({"type":"tool_call","call_id":"t1","subtype":"started","tool_call":{"shell":{}}}),
            serde_json::json!({"type":"result","result":"done","session_id":"sid"}),
        ];
        let body = lines
            .iter()
            .map(|v| format!("printf '%s\\n' '{}'\n", v))
            .collect::<String>();
        std::fs::write(&script, format!("#!/bin/sh\n{body}")).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut session = CursorDriver
            .open_session(
                config(
                    Vendor::Cursor,
                    script.to_string_lossy().into_owned(),
                    capture.to_string_lossy().into_owned(),
                ),
                Arc::new(Client),
            )
            .await
            .unwrap();
        let sink = Sink::default();
        session
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        let events = sink.0.lock().unwrap();
        assert!(events.contains(&AgentEvent::TextDelta("part".into())));
        assert!(events.contains(&AgentEvent::ResponseSnapshot("done".into())));
        assert!(
            events
                .iter()
                .any(|event| matches!(event, AgentEvent::ToolCall { id, .. } if id == "t1"))
        );
    }
    #[tokio::test]
    async fn antigravity_tool_status_and_kind_matrix() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        let cases = [
            ("read", "DONE", "completed"),
            ("edit", "COMPLETED", "completed"),
            ("execute", "ERROR", "failed"),
            ("search", "FAILED", "failed"),
            ("fetch", "ACTIVE", "in_progress"),
            ("unclassified", "RUNNING", "in_progress"),
            ("read", "QUEUED", "pending"),
        ];
        let mut body = String::new();
        for (index, (name, status, _)) in cases.iter().enumerate() {
            let event = serde_json::json!({"event":"step_update", "step_type":"tool", "tool_call_id":format!("id-{index}"), "status":status, "tool_info":{"name":name, "parameters":{"path":"/tmp/file", "command":"cmd"}, "output":"output"}});
            body.push_str(&format!("printf '%s\\n' '{}'\n", event));
        }
        std::fs::write(&script, format!("#!/bin/sh\n{body}")).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut session = AntigravityDriver
            .open_session(
                config(
                    Vendor::Antigravity,
                    script.to_string_lossy().into_owned(),
                    capture.to_string_lossy().into_owned(),
                ),
                Arc::new(Client),
            )
            .await
            .unwrap();
        let sink = Sink::default();
        session
            .prompt(CancellationToken::new(), input(), &sink)
            .await
            .unwrap();
        let events = sink.0.lock().unwrap();
        for (index, (name, _, expected_status)) in cases.iter().enumerate() {
            let expected_kind = if *name == "unclassified" {
                "other"
            } else {
                *name
            };
            assert!(events.iter().any(|event| matches!(event,
                AgentEvent::ToolCall { id, title, kind: Some(kind), status: Some(status), location: Some(location), input: Some(input), output: Some(output) }
                if id == &format!("id-{index}") && title == "/tmp/file" && kind == expected_kind && status == expected_status && location == "/tmp/file" && input["command"] == "cmd" && output == "output"
            )), "missing expected event for {name} / {expected_status}");
        }
    }
    struct BlockingSink(Arc<tokio::sync::Notify>);
    impl EventSink for BlockingSink {
        fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async move {
                self.0.notify_one();
                std::future::pending().await
            })
        }
    }
    #[tokio::test]
    async fn cancelled_blocking_sink_preserves_session_id() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        std::fs::write(&script, "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"result\",\"result\":\"done\",\"session_id\":\"new\"}'\n").unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut cfg = config(
            Vendor::ClaudeCode,
            script.to_string_lossy().into_owned(),
            capture.to_string_lossy().into_owned(),
        );
        cfg.vendor_session_id = Some("old".into());
        let mut session = ClaudeCodeDriver
            .open_session(cfg, Arc::new(Client))
            .await
            .unwrap();
        let entered = Arc::new(tokio::sync::Notify::new());
        let sink = BlockingSink(entered.clone());
        let cancel = CancellationToken::new();
        let cancelling = cancel.clone();
        let (result, ()) = tokio::time::timeout(std::time::Duration::from_secs(8), async {
            tokio::join!(session.prompt(cancel, input(), &sink), async {
                entered.notified().await;
                cancelling.cancel();
            })
        })
        .await
        .expect("cancellation must finish promptly");
        assert!(matches!(result, Err(AgentError::Cancelled)));
        assert_eq!(session.vendor_session_id(), Some("old"));
    }
    #[tokio::test]
    async fn cursor_redacts_explicit_child_environment_on_failure() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        let capture = dir.path().join("capture");
        std::fs::write(
            &script,
            "#!/bin/sh\nprintf '%s\\n' \"$PRIVATE_TEST_TOKEN\" >&2\nexit 9\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut cfg = config(
            Vendor::Cursor,
            script.to_string_lossy().into_owned(),
            capture.to_string_lossy().into_owned(),
        );
        cfg.extra_env
            .insert("PRIVATE_TEST_TOKEN", "test-secret-value-123");
        let mut session = CursorDriver
            .open_session(cfg, Arc::new(Client))
            .await
            .unwrap();
        let error = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap_err()
            .to_string();
        assert!(!error.contains("test-secret-value-123"));
        assert!(error.contains("[REDACTED]"));
    }
    #[tokio::test]
    async fn antigravity_keeps_extra_environment_and_redacts_credentials() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("mock");
        // Echo both an extra variable and a base-environment credential into
        // decoded output first, then fail with the same values on stderr.
        std::fs::write(
            &script,
            "#!/bin/sh\nprintf '{\"event\":\"result\",\"result\":\"%s %s %s\"}\\n' \"$EXTRA_VALUE\" \"$GEMINI_API_KEY\" \"$PLAIN_ID\"\nif [ \"$FAIL\" = 1 ]; then printf '%s %s\\n' \"$EXTRA_VALUE\" \"$GEMINI_API_KEY\" >&2; exit 9; fi\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        for fail in [false, true] {
            let mut cfg = config(
                Vendor::Antigravity,
                script.to_string_lossy().into_owned(),
                String::new(),
            );
            cfg.env
                .insert("GEMINI_API_KEY".into(), "base-credential-456".into());
            cfg.env.insert("PLAIN_ID".into(), "visible-id".into());
            cfg.env
                .insert("FAIL".into(), if fail { "1" } else { "0" }.into());
            cfg.extra_env
                .insert("EXTRA_VALUE", "extra-credential-123_TOKEN");
            let mut session = AntigravityDriver
                .open_session(cfg, Arc::new(Client))
                .await
                .unwrap();
            let sink = Sink::default();
            let result = session
                .prompt(CancellationToken::new(), input(), &sink)
                .await;
            let events = format!("{:?}", sink.0.lock().unwrap());
            assert!(!events.contains("base-credential-456"), "{events}");
            if fail {
                let error = result.unwrap_err().to_string();
                // The extra variable reached the child and was scrubbed.
                assert_eq!(error.matches("[REDACTED]").count(), 2, "{error}");
                assert!(!error.contains("extra-credential-123"), "{error}");
                assert!(!error.contains("base-credential-456"), "{error}");
            } else {
                // EXTRA_VALUE is not credential-named, so a reply may quote it.
                assert_eq!(
                    result.unwrap().result_text,
                    "extra-credential-123_TOKEN [REDACTED] visible-id"
                );
            }
        }
    }
}
