use noko_ai_agents::{
    core::{
        AgentError, ChildEnvironment, EnvMap, PermissionDecision, PermissionOption,
        PermissionOptionKind, PermissionPolicy, RetryPolicy, SecretString, Vendor,
        select_permission_option,
    },
    env::resolve_with_legacy,
};
use proptest::prelude::*;
use std::str::FromStr;

proptest! {
    #[test]
    fn vendor_roundtrips(index in 0usize..Vendor::ALL.len()) {
        let vendor = Vendor::ALL[index];
        prop_assert_eq!(Vendor::from_str(vendor.as_str()), Ok(vendor));
        prop_assert!(!vendor.supports_mcp() || vendor.is_cli());
        prop_assert_eq!(vendor.supports_models(), !vendor.is_cli());
    }

    #[test]
    fn permission_selection_never_selects_an_unoffered_option(
        policy in 0u8..3, kinds in prop::collection::vec(0u8..5, 0..30),
    ) {
        let policy = match policy { 0 => PermissionPolicy::Cancel, 1 => PermissionPolicy::Allow, _ => PermissionPolicy::Reject };
        let options: Vec<_> = kinds.into_iter().enumerate().map(|(index, kind)| PermissionOption {
            id: index.to_string(), name: format!("option {index}"),
            kind: match kind { 0 => PermissionOptionKind::AllowOnce, 1 => PermissionOptionKind::AllowAlways, 2 => PermissionOptionKind::RejectOnce, 3 => PermissionOptionKind::RejectAlways, _ => PermissionOptionKind::Other("unknown".into()) },
        }).collect();
        let decision = select_permission_option(policy, &options);
        if let PermissionDecision::Selected(id) = &decision {
            prop_assert!(options.iter().any(|option| &option.id == id && matches!((policy, &option.kind), (PermissionPolicy::Allow, PermissionOptionKind::AllowOnce | PermissionOptionKind::AllowAlways) | (PermissionPolicy::Reject, PermissionOptionKind::RejectOnce | PermissionOptionKind::RejectAlways))));
        }
        if policy == PermissionPolicy::Cancel { prop_assert_eq!(decision, PermissionDecision::Cancelled); }
    }
}

#[test]
fn vendor_capabilities_and_catalog_are_closed() {
    let expected = [
        Vendor::ClaudeCode,
        Vendor::Codex,
        Vendor::Cursor,
        Vendor::CursorAcp,
        Vendor::KiroAcp,
        Vendor::OpenCodeAcp,
        Vendor::MuseAcp,
        Vendor::PiRpc,
        Vendor::Antigravity,
        Vendor::CursorApi,
        Vendor::OpenAi,
        Vendor::Anthropic,
        Vendor::Gemini,
        Vendor::OpenRouter,
    ];
    assert_eq!(
        Vendor::ALL
            .into_iter()
            .collect::<std::collections::HashSet<_>>(),
        expected.into_iter().collect()
    );
    assert_eq!(Vendor::ALL.len(), expected.len());
    for vendor in Vendor::ALL {
        assert_eq!(Vendor::from_str(vendor.as_str()), Ok(vendor));
    }
    assert_eq!(Vendor::ALL.iter().filter(|v| v.is_cli()).count(), 9);
    assert_eq!(
        Vendor::ALL.iter().filter(|v| v.supports_models()).count(),
        5
    );
    assert!(Vendor::from_str("opencode").is_err());
    assert_eq!(Vendor::OpenCodeAcp.default_executable(), Some("opencode"));
    assert_eq!(Vendor::MuseAcp.default_executable(), Some("muse"));
    assert!(Vendor::MuseAcp.supports_usage());
    assert_eq!(Vendor::ALL.iter().filter(|v| v.supports_usage()).count(), 6);
    assert_eq!(Vendor::PiRpc.default_executable(), Some("pi"));
    assert_eq!(Vendor::PiRpc.as_str(), "pi-rpc");
    assert!(Vendor::PiRpc.is_cli());
    assert_eq!(
        Vendor::Antigravity.pricing_lookup_keys("m"),
        ["gemini/m", "m"]
    );
}

#[test]
fn secrets_are_redacted_from_every_representation() {
    let secret = SecretString::new("sample-sensitive-value");
    let mut env = ChildEnvironment::new();
    env.insert("TOKEN", secret.clone());
    for value in [
        format!("{secret:?}"),
        format!("{secret}"),
        format!("{env:?}"),
        format!("{env}"),
        serde_json::to_string(&env).expect("serialize environment"),
    ] {
        assert!(value.contains("[REDACTED]"));
        assert!(!value.contains("sample-sensitive-value"));
    }
    assert_eq!(
        env.iter_exposed().collect::<Vec<_>>(),
        vec![("TOKEN", "sample-sensitive-value")]
    );
}

#[test]
fn legacy_env_conflicts_fail_closed() {
    let mut env = EnvMap::new();
    env.insert("CANONICAL".into(), "same".into());
    env.insert("LEGACY".into(), "same".into());
    assert_eq!(
        resolve_with_legacy(&env, "CANONICAL", "LEGACY").expect("matching values"),
        Some("same")
    );
    env.insert("LEGACY".into(), "different".into());
    assert!(matches!(
        resolve_with_legacy(&env, "CANONICAL", "LEGACY"),
        Err(AgentError::EnvConflict { .. })
    ));
    env.insert("CANONICAL".into(), String::new());
    assert_eq!(
        resolve_with_legacy(&env, "CANONICAL", "LEGACY").expect("legacy fallback"),
        Some("different")
    );
}

#[test]
fn retry_bounds_are_consistent() {
    assert_eq!(
        RetryPolicy {
            max_attempts: 0,
            initial_delay_ms: 90_000,
            max_delay_ms: 1
        }
        .clamped(),
        RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 60_000,
            max_delay_ms: 60_000
        }
    );
}

#[test]
fn readiness_is_protocol_first_and_ignores_empty_path_segments() {
    use noko_ai_agents::executor::{
        DefaultReadinessChecker, ReadinessChecker, ReadinessDetail, ReadinessParams,
        ReadinessStatus,
    };
    let mut params = ReadinessParams {
        vendor: Vendor::Codex,
        protocol_version: "bad".into(),
        executable: Some("missing-noko-executable".into()),
        api_key_env: None,
        env: EnvMap::new(),
    };
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Unavailable(ReadinessDetail::UnsupportedVersion)
    );
    params.protocol_version = "1.0".into();
    params.env.insert("PATH".into(), "::".into());
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Unavailable(ReadinessDetail::MissingExecutable)
    );
    params.vendor = Vendor::OpenAi;
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Unavailable(ReadinessDetail::MissingCredential)
    );
    params.env.insert("OPENAI_API_KEY".into(), "secret".into());
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Ready
    );
    params.protocol_version = "bad".into();
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Unavailable(ReadinessDetail::UnsupportedVersion)
    );

    struct RestoreCwd(std::path::PathBuf);
    impl Drop for RestoreCwd {
        fn drop(&mut self) {
            std::env::set_current_dir(&self.0).expect("restore original working directory");
        }
    }
    let temp = tempfile::tempdir().expect("create temporary executable directory");
    let executable = temp.path().join("noko-test-cli");
    let non_executable = temp.path().join("noko-non-exec");
    std::fs::write(&executable, b"test").expect("create executable fixture");
    std::fs::write(&non_executable, b"test").expect("create non-executable fixture");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755))
            .expect("mark fixture executable");
        std::fs::set_permissions(&non_executable, std::fs::Permissions::from_mode(0o644))
            .expect("mark fixture non-executable");
    }
    let original_cwd = std::env::current_dir().expect("get original working directory");
    let _restore_cwd = RestoreCwd(original_cwd);
    std::env::set_current_dir(temp.path()).expect("enter temporary directory");

    params.vendor = Vendor::Codex;
    params.protocol_version = "1.0".into();
    params.env.clear();
    params.executable = Some("./noko-test-cli".into());
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Ready
    );
    params.protocol_version = "bad".into();
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Unavailable(ReadinessDetail::UnsupportedVersion)
    );
    params.protocol_version = "1.0".into();
    params.executable = Some("noko-test-cli".into());
    let separator = if cfg!(windows) { ';' } else { ':' };
    for path in [String::new(), format!("{separator}{separator}")] {
        params.env.insert("PATH".into(), path);
        assert_eq!(
            DefaultReadinessChecker.readiness(&params),
            ReadinessStatus::Unavailable(ReadinessDetail::MissingExecutable)
        );
    }
    params.env.insert(
        "PATH".into(),
        format!("{separator}{separator}{}{separator}", temp.path().display()),
    );
    assert_eq!(
        DefaultReadinessChecker.readiness(&params),
        ReadinessStatus::Ready
    );
    #[cfg(unix)]
    {
        params.executable = Some("noko-non-exec".into());
        assert_eq!(
            DefaultReadinessChecker.readiness(&params),
            ReadinessStatus::Unavailable(ReadinessDetail::MissingExecutable)
        );
    }
}

#[tokio::test]
async fn scripted_executor_delivers_events_permissions_and_home_kept() {
    use noko_ai_agents::{
        core::{
            AgentEvent, AuthCoordinationPolicy, CodexError, HomeKeptReason, PermissionMode,
            PermissionPrompt, SessionConfig, TurnInput, TurnResult,
        },
        executor::{
            BoxFuture, ClientHandle, EventSink, Executor, ScriptedExecutor, ScriptedSession,
            ScriptedStep,
        },
    };
    use std::{
        path::PathBuf,
        sync::{Arc, Mutex},
    };
    use tokio_util::sync::CancellationToken;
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
    #[derive(Default)]
    struct Client(Mutex<usize>);
    impl ClientHandle for Client {
        fn request_permission(
            &self,
            _: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async move {
                *self.0.lock().unwrap() += 1;
                PermissionDecision::Cancelled
            })
        }
    }
    let result = TurnResult {
        result_text: "done".into(),
        vendor_session_id: None,
        usage: None,
        stop_reason: "end".into(),
    };
    let prompt = PermissionPrompt {
        tool_call_id: "1".into(),
        title: "tool".into(),
        kind: None,
        options: vec![],
        raw_input: None,
    };
    let mut script = ScriptedSession::new(
        vec![
            ScriptedStep::Event(AgentEvent::TextDelta("hello".into())),
            ScriptedStep::Permission(prompt),
        ],
        result,
    );
    script.close_error = Some(
        CodexError::HomeKept {
            dir: PathBuf::from("/tmp/retained"),
            reason: HomeKeptReason::WriteFailed,
        }
        .into(),
    );
    let executor = ScriptedExecutor::new(vec![script]);
    let config = SessionConfig {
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
    let client = Arc::new(Client::default());
    let sink = Sink::default();
    let mut session = executor.open_session(config, client.clone()).await.unwrap();
    let input = TurnInput {
        prompt: "hi".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    assert_eq!(
        session
            .prompt(CancellationToken::new(), input, &sink)
            .await
            .unwrap()
            .result_text,
        "done"
    );
    assert_eq!(sink.0.lock().unwrap().len(), 1);
    assert_eq!(*client.0.lock().unwrap(), 1);
    assert_eq!(
        session
            .close()
            .await
            .unwrap_err()
            .codex_home_kept()
            .unwrap()
            .1,
        HomeKeptReason::WriteFailed
    );
}

#[test]
fn executable_alias_conflicts_are_rejected() {
    use noko_ai_agents::env::resolve_vendor_executable;
    let mut env = EnvMap::new();
    env.insert("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE".into(), "one".into());
    env.insert("RIELA_ANTIGRAVITY_AGENT_EXECUTABLE".into(), "two".into());
    assert!(matches!(
        resolve_vendor_executable(Vendor::Antigravity, None, &env),
        Err(AgentError::EnvConflict { .. })
    ));
    assert_eq!(
        resolve_vendor_executable(Vendor::Antigravity, Some("explicit"), &env).unwrap(),
        "explicit"
    );
}

#[tokio::test]
async fn scripted_session_honors_cancellation() {
    use noko_ai_agents::{
        core::{AgentEvent, TurnInput, TurnResult},
        executor::{BoxFuture, EventSink, ScriptedSession, ScriptedStep, Session},
    };
    use tokio_util::sync::CancellationToken;
    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async { Ok(()) })
        }
    }
    let mut session = ScriptedSession::new(
        vec![ScriptedStep::Event(AgentEvent::TextDelta("unseen".into()))],
        TurnResult {
            result_text: "done".into(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end".into(),
        },
    );
    let cancel = CancellationToken::new();
    cancel.cancel();
    let input = TurnInput {
        prompt: "".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    assert!(matches!(
        session.prompt(cancel, input, &Sink).await,
        Err(AgentError::Cancelled)
    ));
}

#[test]
fn executable_aliases_resolve_for_all_cli_vendors() {
    use noko_ai_agents::env::resolve_vendor_executable;
    for (vendor, canonical, legacy) in [
        (
            Vendor::ClaudeCode,
            "NOKO_CLAUDE_CODE_AGENT_EXECUTABLE",
            "RIELA_CLAUDE_CODE_AGENT_EXECUTABLE",
        ),
        (
            Vendor::Codex,
            "NOKO_CODEX_AGENT_EXECUTABLE",
            "RIELA_CODEX_AGENT_EXECUTABLE",
        ),
        (
            Vendor::Cursor,
            "NOKO_CURSOR_CLI_AGENT_EXECUTABLE",
            "RIELA_CURSOR_CLI_AGENT_EXECUTABLE",
        ),
        (
            Vendor::Antigravity,
            "NOKO_ANTIGRAVITY_AGENT_EXECUTABLE",
            "RIELA_ANTIGRAVITY_AGENT_EXECUTABLE",
        ),
    ] {
        let mut env = EnvMap::new();
        env.insert(canonical.into(), "canonical".into());
        assert_eq!(
            resolve_vendor_executable(vendor, None, &env).unwrap(),
            "canonical"
        );
        env.remove(canonical);
        env.insert(legacy.into(), "legacy".into());
        assert_eq!(
            resolve_vendor_executable(vendor, None, &env).unwrap(),
            "legacy"
        );
        env.insert(canonical.into(), String::new());
        assert_eq!(
            resolve_vendor_executable(vendor, None, &env).unwrap(),
            "legacy"
        );
        env.insert(canonical.into(), "canonical".into());
        assert!(
            matches!(resolve_vendor_executable(vendor, None, &env), Err(AgentError::EnvConflict { canonical: ref c, legacy: ref l }) if c == canonical && l == legacy)
        );
        assert_eq!(
            resolve_vendor_executable(vendor, Some("explicit"), &env).unwrap(),
            "explicit"
        );
    }
    for vendor in Vendor::ALL.into_iter().filter(|vendor| !vendor.is_cli()) {
        assert!(matches!(
            resolve_vendor_executable(vendor, None, &EnvMap::new()),
            Err(AgentError::InvalidParams(_))
        ));
    }
}

#[tokio::test]
async fn scripted_permission_finishes_cancellation_cleanup_before_returning() {
    use noko_ai_agents::{
        core::{
            AgentEvent, AuthCoordinationPolicy, PermissionMode, PermissionPrompt, SessionConfig,
            TurnInput, TurnResult,
        },
        executor::{
            BoxFuture, ClientHandle, EventSink, Executor, ScriptedExecutor, ScriptedSession,
            ScriptedStep,
        },
    };
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    use tokio::sync::Notify;
    use tokio_util::sync::CancellationToken;
    struct Client {
        entered: Notify,
        cleaned: AtomicBool,
    }
    impl ClientHandle for Client {
        fn request_permission(
            &self,
            cancel: CancellationToken,
            _: PermissionPrompt,
        ) -> BoxFuture<'_, PermissionDecision> {
            Box::pin(async move {
                self.entered.notify_one();
                cancel.cancelled().await;
                tokio::task::yield_now().await;
                self.cleaned.store(true, Ordering::SeqCst);
                PermissionDecision::Cancelled
            })
        }
    }
    struct Sink(AtomicBool);
    impl EventSink for Sink {
        fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
            Box::pin(async move {
                self.0.store(true, Ordering::SeqCst);
                Ok(())
            })
        }
    }
    let client = Arc::new(Client {
        entered: Notify::new(),
        cleaned: AtomicBool::new(false),
    });
    let sink = Sink(AtomicBool::new(false));
    let script = ScriptedSession::new(
        vec![
            ScriptedStep::Permission(PermissionPrompt {
                tool_call_id: "1".into(),
                title: "tool".into(),
                kind: None,
                options: vec![],
                raw_input: None,
            }),
            ScriptedStep::Event(AgentEvent::TextDelta("unseen".into())),
        ],
        TurnResult {
            result_text: "done".into(),
            vendor_session_id: None,
            usage: None,
            stop_reason: "end".into(),
        },
    );
    let executor = ScriptedExecutor::new(vec![script]);
    let config = SessionConfig {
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
    let mut session = executor.open_session(config, client.clone()).await.unwrap();
    let cancel = CancellationToken::new();
    let input = TurnInput {
        prompt: "hi".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    let prompt = session.prompt(cancel.clone(), input, &sink);
    let cancel_when_entered = async {
        client.entered.notified().await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(prompt, cancel_when_entered);
    assert!(matches!(result, Err(AgentError::Cancelled)));
    assert!(client.cleaned.load(Ordering::SeqCst));
    assert!(!sink.0.load(Ordering::SeqCst));
}
