use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use crate::{AgentAdapter, AgentBackend, AgentHostConfig};
use noko_acp::{client::ClientHandler, wire::AcpError};
use noko_ai_agents::{
    agent::AgentConfig,
    core::{
        AgentError, AgentEvent, AuthCoordinationPolicy, ChildEnvironment, EnvMap, PermissionMode,
        RetryPolicy, SessionConfig, TurnInput, TurnResult,
    },
    executor::{
        BoxFuture, ClientHandle, EventSink, Executor, ScriptedExecutor, ScriptedSession,
        ScriptedStep, Session,
    },
    inproc::HostOptions,
};
use noko_redact::Redactor;
use noko_session::{
    BackendSessionId, FollowUpSender, NodeAdapter, NodePayload, ToolPolicy, ToolPolicyPreset,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Handler(Mutex<Vec<Value>>);
impl ClientHandler for Handler {
    fn on_session_update_v1<'a>(&'a self, update: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push(update.clone());
        })
    }
    fn on_session_update_v2<'a>(&'a self, update: &'a Value) -> BoxFuture<'a, ()> {
        self.on_session_update_v1(update)
    }
    fn handle_request<'a>(
        &'a self,
        _: CancellationToken,
        _: &'a str,
        _: Value,
    ) -> BoxFuture<'a, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"outcome":{"outcome":"cancelled"}})) })
    }
}
struct CaptureExecutor {
    inner: ScriptedExecutor,
    configs: Mutex<Vec<SessionConfig>>,
}
impl Executor for CaptureExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        self.configs.lock().unwrap().push(config.clone());
        self.inner.open_session(config, client)
    }
}
fn session(steps: Vec<ScriptedStep>, id: Option<&str>) -> ScriptedSession {
    ScriptedSession::new(
        steps,
        TurnResult {
            result_text: "result secret-token".into(),
            vendor_session_id: id.map(str::to_owned),
            usage: None,
            stop_reason: "end_turn".into(),
        },
    )
}
fn adapter(
    executor: Arc<dyn Executor>,
    handler: Arc<dyn ClientHandler>,
    deadline: Duration,
) -> AgentAdapter {
    adapter_with_backend(
        executor,
        handler,
        deadline,
        CancellationToken::new(),
        AgentBackend::Codex,
    )
}
fn adapter_with_cancel(
    executor: Arc<dyn Executor>,
    handler: Arc<dyn ClientHandler>,
    deadline: Duration,
    cancel: CancellationToken,
) -> AgentAdapter {
    adapter_with_backend(executor, handler, deadline, cancel, AgentBackend::Codex)
}
fn adapter_with_backend(
    executor: Arc<dyn Executor>,
    handler: Arc<dyn ClientHandler>,
    deadline: Duration,
    cancel: CancellationToken,
    backend: AgentBackend,
) -> AgentAdapter {
    adapter_with_cleanup(
        executor,
        handler,
        deadline,
        cancel,
        backend,
        Duration::from_secs(1),
    )
}
fn adapter_with_cleanup(
    executor: Arc<dyn Executor>,
    handler: Arc<dyn ClientHandler>,
    deadline: Duration,
    cancel: CancellationToken,
    backend: AgentBackend,
    cleanup_timeout: Duration,
) -> AgentAdapter {
    let env = EnvMap::new();
    let vendor = backend.vendor();
    let config = SessionConfig {
        vendor,
        protocol_version: "1.0".into(),
        model: None,
        system_prompt: None,
        working_dir: Some("/tmp".into()),
        executable: None,
        arguments: vec![],
        env: env.clone(),
        extra_env: ChildEnvironment::new(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::Ask,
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
    };
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-token");
    AgentAdapter::new(AgentHostConfig {
        backend,
        executor,
        handler,
        options: HostOptions {
            env,
            agent_config: AgentConfig {
                default_vendor: vendor,
                default_config: config,
                permission_cancel_grace: Duration::from_millis(100),
                allowed_tool_kinds: Default::default(),
            },
            pipe_capacity: 65536,
            clock: Arc::new(noko_clock::SystemClock),
            decorator: None,
        },
        cancel,
        deadline,
        cleanup_timeout,
        redactor,
    })
    .unwrap()
}
fn payload() -> NodePayload {
    NodePayload {
        input: json!({"prompt":"hello"}),
        tool_policy: ToolPolicy {
            preset: ToolPolicyPreset::Default,
        },
    }
}

#[tokio::test]
async fn completed_and_stale_identities_cannot_start_remote_work() {
    for backend in [
        AgentBackend::Codex,
        AgentBackend::CursorSdk,
        AgentBackend::Anthropic,
    ] {
        let executor = Arc::new(CaptureExecutor {
            inner: ScriptedExecutor::new(vec![
                session(vec![], Some("backend-1")),
                session(vec![], None),
            ]),
            configs: Mutex::new(vec![]),
        });
        let adapter = adapter_with_backend(
            executor.clone(),
            Arc::new(Handler::default()),
            Duration::from_secs(2),
            CancellationToken::new(),
            backend,
        );
        let id = BackendSessionId::new("backend-1").unwrap();
        adapter.execute(&payload()).await.unwrap();
        assert!(
            adapter
                .send_follow_up(&id, "follow", CancellationToken::new())
                .await
                .is_err()
        );
        assert_eq!(executor.configs.lock().unwrap().len(), 1);
        adapter.execute(&payload()).await.unwrap();
        assert!(adapter.observed_backend_session().is_none());
        assert!(
            adapter
                .send_follow_up(&id, "follow", CancellationToken::new())
                .await
                .is_err()
        );
        assert_eq!(executor.configs.lock().unwrap().len(), 2);
    }
}

#[tokio::test]
async fn production_execution_redacts_output_and_activity() {
    let executor = Arc::new(ScriptedExecutor::new(vec![session(
        vec![ScriptedStep::Event(AgentEvent::TextDelta(
            "activity secret-token".into(),
        ))],
        None,
    )]));
    let handler = Arc::new(Handler::default());
    let adapter = adapter(executor, handler.clone(), Duration::from_secs(2));
    let output = adapter.execute(&payload()).await.unwrap();
    assert_eq!(output.output["text"], "result [REDACTED]");
    let activities = handler.0.lock().unwrap();
    assert!(!activities.is_empty());
    assert!(!format!("{activities:?}").contains("secret-token"));
    assert!(format!("{activities:?}").contains("[REDACTED]"));
}

#[tokio::test]
async fn production_split_secret_activity_is_redacted_across_deltas() {
    let executor = Arc::new(ScriptedExecutor::new(vec![session(
        vec![
            ScriptedStep::Event(AgentEvent::TextDelta("before secret-".into())),
            ScriptedStep::Event(AgentEvent::TextDelta("token after".into())),
        ],
        None,
    )]));
    let handler = Arc::new(Handler::default());
    let adapter = adapter(executor, handler.clone(), Duration::from_secs(2));
    adapter.execute(&payload()).await.unwrap();
    let activities = handler.0.lock().unwrap();
    let joined: String = activities
        .iter()
        .filter_map(|value| {
            value
                .pointer("/update/content/text")
                .or_else(|| value.pointer("/content/text"))
                .and_then(Value::as_str)
        })
        .collect();
    assert_eq!(joined, "before [REDACTED] after");
}

#[tokio::test]
async fn production_execution_obeys_deadline() {
    let executor = Arc::new(ScriptedExecutor::new(vec![session(
        vec![ScriptedStep::Delay(Duration::from_secs(10))],
        None,
    )]));
    let adapter = adapter(
        executor,
        Arc::new(Handler::default()),
        Duration::from_millis(30),
    );
    let started = tokio::time::Instant::now();
    let error = adapter.execute(&payload()).await.unwrap_err();
    assert!(error.to_string().contains("deadline"));
    assert!(started.elapsed() < Duration::from_secs(2));
    assert!(adapter.observed_backend_session().is_none());
}

struct CountPromptExecutor {
    inner: ScriptedExecutor,
    opens: Mutex<usize>,
    prompts: Arc<std::sync::atomic::AtomicUsize>,
}
struct CountPromptSession {
    inner: Box<dyn Session>,
    prompts: Arc<std::sync::atomic::AtomicUsize>,
}
impl Executor for CountPromptExecutor {
    fn open_session(
        &self,
        config: SessionConfig,
        client: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        *self.opens.lock().unwrap() += 1;
        Box::pin(async move {
            let inner = self.inner.open_session(config, client).await?;
            Ok(Box::new(CountPromptSession {
                inner,
                prompts: self.prompts.clone(),
            }) as Box<dyn Session>)
        })
    }
}
impl Session for CountPromptSession {
    fn prompt<'a>(
        &'a mut self,
        cancel: CancellationToken,
        input: TurnInput,
        sink: &'a dyn EventSink,
    ) -> BoxFuture<'a, Result<TurnResult, AgentError>> {
        self.prompts
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.inner.prompt(cancel, input, sink)
    }
    fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        self.inner.interrupt()
    }
    fn vendor_session_id(&self) -> Option<&str> {
        self.inner.vendor_session_id()
    }
    fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>> {
        self.inner.close()
    }
}

struct RejectOpen(Mutex<usize>);
impl Executor for RejectOpen {
    fn open_session(
        &self,
        _: SessionConfig,
        _: Arc<dyn ClientHandle>,
    ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
        *self.0.lock().unwrap() += 1;
        Box::pin(async { Err(AgentError::InvalidParams("secret-token".into())) })
    }
}

#[tokio::test]
async fn production_session_open_invalid_params_is_non_retryable_and_redacted() {
    let executor = Arc::new(RejectOpen(Mutex::new(0)));
    let adapter = adapter(
        executor.clone(),
        Arc::new(Handler::default()),
        Duration::from_secs(2),
    );
    let error = adapter.execute(&payload()).await.unwrap_err().to_string();
    assert!(error.contains("non-retryable ACP -32602"), "{error}");
    assert!(!error.contains("secret-token"));
    assert_eq!(*executor.0.lock().unwrap(), 1);
}

#[tokio::test]
async fn production_invalid_params_is_non_retryable_and_redacted() {
    let executor = Arc::new(CountPromptExecutor {
        inner: ScriptedExecutor::new(vec![session(
            vec![ScriptedStep::Error(AgentError::InvalidParams(
                "secret-token".into(),
            ))],
            None,
        )]),
        opens: Mutex::new(0),
        prompts: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
    });
    let adapter = adapter(
        executor.clone(),
        Arc::new(Handler::default()),
        Duration::from_secs(2),
    );
    let error = adapter.execute(&payload()).await.unwrap_err().to_string();
    assert!(error.contains("non-retryable ACP -32602"), "{error}");
    assert!(!error.contains("secret-token"));
    assert_eq!(*executor.opens.lock().unwrap(), 1);
    assert_eq!(
        executor.prompts.load(std::sync::atomic::Ordering::SeqCst),
        1
    );
}

#[tokio::test]
async fn an_ephemeral_resume_refusal_maps_through_the_agent_adapter() {
    let executor = Arc::new(CountPromptExecutor {
        inner: ScriptedExecutor::new(vec![session(
            vec![ScriptedStep::Error(AgentError::InvalidParams(
                noko_ai_agents::core::RESUME_REFUSED_EPHEMERAL.into(),
            ))],
            None,
        )]),
        opens: Mutex::new(0),
        prompts: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
    });
    let adapter = adapter(
        executor.clone(),
        Arc::new(Handler::default()),
        Duration::from_secs(2),
    );
    let error = adapter.execute(&payload()).await.unwrap_err().to_string();
    assert!(
        error.ends_with(
            "non-retryable ACP -32602 invalid parameters: ephemeral sessions cannot resume"
        ),
        "{error}"
    );
    assert_eq!(*executor.opens.lock().unwrap(), 1);
}

struct PendingHandler(tokio::sync::Semaphore);
impl ClientHandler for PendingHandler {
    fn on_session_update_v1<'a>(&'a self, _: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async {})
    }
    fn on_session_update_v2<'a>(&'a self, _: &'a Value) -> BoxFuture<'a, ()> {
        Box::pin(async {})
    }
    fn handle_request<'a>(
        &'a self,
        _: CancellationToken,
        _: &'a str,
        _: Value,
    ) -> BoxFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move {
            self.0.add_permits(1);
            std::future::pending().await
        })
    }
}
#[tokio::test]
async fn production_cancellation_with_pending_permission_is_bounded() {
    use noko_ai_agents::core::{PermissionOption, PermissionOptionKind, PermissionPrompt};
    let executor = Arc::new(ScriptedExecutor::new(vec![session(
        vec![ScriptedStep::Permission(PermissionPrompt {
            tool_call_id: "call".into(),
            title: "request".into(),
            kind: None,
            options: vec![PermissionOption {
                id: "allow".into(),
                kind: PermissionOptionKind::AllowOnce,
                name: "Allow".into(),
            }],
            raw_input: None,
        })],
        None,
    )]));
    let handler = Arc::new(PendingHandler(tokio::sync::Semaphore::new(0)));
    let cancel = CancellationToken::new();
    let adapter = adapter_with_cancel(
        executor,
        handler.clone(),
        Duration::from_secs(5),
        cancel.clone(),
    );
    let payload = payload();
    let operation = adapter.execute(&payload);
    tokio::pin!(operation);
    tokio::select! {
        result = &mut operation => panic!("operation ended before permission: {result:?}"),
        permit = tokio::time::timeout(Duration::from_secs(2), handler.0.acquire()) => { permit.unwrap().unwrap().forget(); }
    }
    cancel.cancel();
    let error = tokio::time::timeout(Duration::from_secs(2), operation)
        .await
        .unwrap()
        .unwrap_err();
    assert!(error.to_string().contains("cancelled"));
    let trace = adapter.trace.lock().unwrap();
    let prompt = trace
        .iter()
        .find(|entry| entry["event"] == "write" && entry["message"]["method"] == "session/prompt")
        .unwrap();
    let permission = trace
        .iter()
        .find(|entry| {
            entry["event"] == "read" && entry["message"]["method"] == "session/request_permission"
        })
        .unwrap();
    let prompt_id = &prompt["message"]["id"];
    let permission_id = &permission["message"]["id"];
    assert!(trace.iter().any(|entry| entry["event"] == "write"
        && entry["message"]["method"] == "$/cancel_request"
        && entry["message"]["params"]["requestId"] == *prompt_id));
    let reply_index = trace
        .iter()
        .position(|entry| {
            entry["event"] == "write"
                && entry["message"]["id"] == *permission_id
                && entry["message"]["result"]["outcome"]["outcome"] == "cancelled"
        })
        .unwrap();
    let close_index = trace
        .iter()
        .position(|entry| entry["event"] == "host-close")
        .unwrap();
    assert!(reply_index < close_index);
}

#[cfg(unix)]
#[tokio::test]
async fn monitored_codex_activity_projects_redacted_real_server_updates() {
    use noko_ai_agents::driver::codex::CodexDriver;
    use noko_runner::dispatch::{
        AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
    };
    use noko_session::AdapterFuture;
    use std::os::unix::fs::PermissionsExt;

    // Startup is synchronized by the fixture's protocol replies. Keep the
    // driver's startup guard from expiring while the test machine is busy,
    // while preserving real-time cleanup guards for child process teardown.
    struct FixtureClock;
    impl noko_clock::Clock for FixtureClock {
        fn now(&self) -> noko_clock::InstantUtc {
            noko_clock::Clock::now(&noko_clock::SystemClock)
        }
        fn sleep(
            &self,
            duration: Duration,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
            if duration >= Duration::from_secs(10) {
                Box::pin(std::future::pending())
            } else {
                Box::pin(tokio::time::sleep(duration))
            }
        }
        fn sleep_until(
            &self,
            deadline: noko_clock::InstantUtc,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + '_>> {
            self.sleep(
                deadline
                    .signed_duration_since(self.now())
                    .to_std()
                    .unwrap_or_default(),
            )
        }
    }
    struct LocalCodex {
        driver: CodexDriver,
        executable: String,
    }
    impl Executor for LocalCodex {
        fn open_session(
            &self,
            mut config: SessionConfig,
            client: Arc<dyn ClientHandle>,
        ) -> BoxFuture<'_, Result<Box<dyn Session>, AgentError>> {
            config.executable = Some(self.executable.clone());
            self.driver.open_session(config, client)
        }
    }
    #[derive(Default)]
    struct Events(Mutex<Vec<ObservedBackendEvent>>);
    impl AttemptEventSink for Events {
        fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push(event);
                Ok(())
            })
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join("codex");
    std::fs::write(
        &executable,
        r##"#!/bin/sh
IFS= read -r initialize || exit 10
case "$initialize" in *'"method":"initialize"'*) ;; *) exit 11;; esac
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 12
IFS= read -r thread || exit 13
case "$thread" in *'"method":"thread/start"'*) ;; *) exit 14;; esac
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 15
case "$turn" in *'"method":"turn/start"'*) ;; *) exit 16;; esac
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"item/agentMessage/delta","params":{"delta":"ordinary activity secret-token continues"}}'
printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}'
while IFS= read -r ignored; do :; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = Arc::new(LocalCodex {
        driver: CodexDriver::new(Arc::new(FixtureClock)),
        executable: executable.to_string_lossy().into_owned(),
    });
    // The real Codex driver can spend up to its two-second process-group grace
    // period stopping this fixture; leave room for the rest of host shutdown.
    let adapter = adapter_with_cleanup(
        executor,
        Arc::new(Handler::default()),
        Duration::from_secs(120),
        CancellationToken::new(),
        AgentBackend::Codex,
        Duration::from_secs(5),
    );
    let events = Arc::new(Events::default());
    let context = AttemptExecutionContext {
        session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
        step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
            .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: std::time::Duration::from_secs(1),
        events: events.clone(),
    };
    let result = adapter.execute_monitored(&payload(), &context).await;
    result.unwrap();
    let events = events.0.lock().unwrap();
    let text: String = events
        .iter()
        .filter_map(|event| event.streamed_text_delta.as_deref())
        .collect();
    assert!(
        text.starts_with("ordinary activity [REDACTED] continue"),
        "{text}"
    );
    assert!(
        events
            .iter()
            .any(|event| !event.is_heartbeat && event.streamed_text_delta.is_some())
    );
    assert!(!format!("{events:?}").contains("secret-token"));
}

#[tokio::test]
async fn scripted_permission_reaches_library_events_and_answer_resumes() {
    use noko_ai_agents::core::{PermissionOption, PermissionOptionKind, PermissionPrompt};
    use noko_runner::{
        dispatch::{
            AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
        },
        library_events::{Interaction, LibraryEvent, LibraryEvents},
    };
    use noko_session::{AdapterError, AdapterFuture};
    struct BridgeSink(LibraryEvents);
    impl AttemptEventSink for BridgeSink {
        fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
            Box::pin(async { Ok(()) })
        }
        fn request<'a>(&'a self, id: String, interaction: Interaction) -> AdapterFuture<'a, Value> {
            Box::pin(async move {
                self.0
                    .request(id, interaction)
                    .await
                    .map_err(|e| AdapterError(e.to_string()))
            })
        }
    }
    let executor = Arc::new(ScriptedExecutor::new(vec![session(
        vec![ScriptedStep::Permission(PermissionPrompt {
            tool_call_id: "call".into(),
            title: "Approve secret-token".into(),
            kind: None,
            options: vec![PermissionOption {
                id: "allow".into(),
                kind: PermissionOptionKind::AllowOnce,
                name: "Allow".into(),
            }],
            raw_input: None,
        })],
        None,
    )]));
    let agent = adapter(
        executor,
        Arc::new(Handler::default()),
        Duration::from_secs(5),
    );
    let bridge = LibraryEvents::new(noko_session::SessionId::new("session").unwrap(), 8);
    let mut events = bridge.subscribe();
    let ctx = AttemptExecutionContext {
        session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
        step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
            .unwrap(),
        cancel: CancellationToken::new(),
        teardown_timeout: Duration::from_secs(1),
        events: Arc::new(BridgeSink(bridge.clone())),
    };
    let input = payload();
    let run = agent.execute_monitored(&input, &ctx);
    tokio::pin!(run);
    let request_id = tokio::select! {
        result = &mut run => panic!("agent completed before answer: {result:?}"),
        event = tokio::time::timeout(Duration::from_secs(2), events.recv()) => match event.unwrap().unwrap() {
            LibraryEvent::Question { request_id, interaction: Interaction::Permission { action, options }, .. } => {
                assert_eq!(action, "Approve [REDACTED]");
                assert_eq!(options, ["allow"]);
                request_id
            }
            other => panic!("unexpected event: {other:?}"),
        },
    };
    bridge.answer(&request_id, json!("allow")).unwrap();
    tokio::time::timeout(Duration::from_secs(2), run)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn reported_turn_usage_becomes_a_usage_event_and_absent_usage_stays_unknown() {
    use noko_ai_agents::core::Usage;
    use noko_runner::dispatch::{
        AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
    };
    #[derive(Default)]
    struct Events(Mutex<Vec<ObservedBackendEvent>>);
    impl AttemptEventSink for Events {
        fn on_event(&self, event: ObservedBackendEvent) -> noko_session::AdapterFuture<'_, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push(event);
                Ok(())
            })
        }
    }
    let reported = |input_tokens, output_tokens| Usage {
        input_tokens,
        output_tokens,
        cached_input_tokens: None,
        reasoning_output_tokens: None,
        total_tokens: None,
        context_used: None,
        context_window: None,
        cost_usd: None,
    };
    // A turn that fails on its stop reason has still spent its tokens.
    for (backend, usage, stop_reason, expected) in [
        (
            AgentBackend::ClaudeCode,
            Some(reported(Some(7), Some(3))),
            "end_turn",
            Some(json!({"input_tokens":7,"output_tokens":3,"total_tokens":10})),
        ),
        (
            AgentBackend::OpenCodeAcp,
            Some(reported(Some(7), None)),
            "end_turn",
            Some(json!({"input_tokens":7})),
        ),
        (
            AgentBackend::ClaudeCode,
            Some(reported(Some(7), Some(3))),
            "max_tokens",
            Some(json!({"input_tokens":7,"output_tokens":3,"total_tokens":10})),
        ),
        (AgentBackend::CursorCli, None, "end_turn", None),
        // A vendor total wins end to end, even when it is not the sum.
        (
            AgentBackend::ClaudeCode,
            Some(Usage {
                total_tokens: Some(42),
                ..reported(Some(7), Some(3))
            }),
            "end_turn",
            Some(json!({"input_tokens":7,"output_tokens":3,"total_tokens":42})),
        ),
    ] {
        let scripted = ScriptedSession::new(
            vec![],
            TurnResult {
                result_text: "done".into(),
                vendor_session_id: None,
                usage,
                stop_reason: stop_reason.into(),
            },
        );
        let agent = adapter_with_backend(
            Arc::new(ScriptedExecutor::new(vec![scripted])),
            Arc::new(Handler::default()),
            Duration::from_secs(5),
            CancellationToken::new(),
            backend,
        );
        let events = Arc::new(Events::default());
        let ctx = AttemptExecutionContext {
            session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
            step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
                .unwrap(),
            cancel: CancellationToken::new(),
            teardown_timeout: Duration::from_secs(1),
            events: events.clone(),
        };
        let outcome = agent.execute_monitored(&payload(), &ctx).await;
        assert_eq!(outcome.is_ok(), stop_reason == "end_turn", "{stop_reason}");
        let events = events.0.lock().unwrap();
        let found: Vec<_> = events
            .iter()
            .filter(|event| event.kind == "usage")
            .map(|event| event.payload.clone())
            .collect();
        assert_eq!(
            found,
            expected.into_iter().collect::<Vec<_>>(),
            "{backend:?}"
        );
    }
}
