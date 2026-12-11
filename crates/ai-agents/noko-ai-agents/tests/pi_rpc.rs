#![cfg(unix)]
#[path = "pi_rpc/synthetic_pi.rs"]
mod synthetic_pi;
use noko_ai_agents::{
    core::*,
    driver::pi_rpc::{
        ConfinedPiExecutor,
        policy::{PiGrant, PiLaunchRequest, admit},
    },
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use std::{
    collections::BTreeSet,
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
fn config() -> SessionConfig {
    SessionConfig {
        vendor: Vendor::PiRpc,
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
        prompt: "hello".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    }
}
fn executor(dir: &std::path::Path, scenario: &str) -> ConfinedPiExecutor {
    ConfinedPiExecutor::new(
        synthetic_pi::install(dir, scenario),
        dir.to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
}
fn launch(dir: &std::path::Path) -> serde_json::Value {
    serde_json::from_slice(&std::fs::read(dir.join("launch.json")).unwrap()).unwrap()
}
fn commands(dir: &std::path::Path) -> Vec<serde_json::Value> {
    std::fs::read_to_string(dir.join("commands.jsonl"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}
#[tokio::test]
async fn streams_lf_framed_unicode_and_default_flags() {
    let dir = tempfile::tempdir().unwrap();
    let mut session = executor(dir.path(), "normal")
        .open_session(config(), Arc::new(Client))
        .await
        .unwrap();
    let sink = Sink::default();
    let result = session
        .prompt(CancellationToken::new(), input(), &sink)
        .await
        .unwrap();
    assert_eq!(result.result_text, "hello\u{2028}world");
    assert_eq!(
        *sink.0.lock().unwrap(),
        vec![AgentEvent::TextDelta("hello\u{2028}world".into())]
    );
    let launch = launch(dir.path());
    assert_eq!(
        launch["argv"],
        serde_json::json!([
            "--mode",
            "rpc",
            "--no-session",
            "--no-extensions",
            "--no-skills",
            "--no-prompt-templates",
            "--no-themes",
            "--no-context-files",
            "--no-mcp",
            "--no-approve",
            "--no-tools"
        ])
    );
    assert!(
        !launch["env"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "OPENROUTER_API_KEY")
    );
    session.close().await.unwrap();
}
#[tokio::test]
async fn model_and_credential_are_granted_independently() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = config();
    cfg.model = Some("vendor/model".into());
    cfg.extra_env.insert("OPENROUTER_API_KEY", "test-key");
    let exec = executor(dir.path(), "normal").with_allowed_model("vendor/model".into());
    assert!(
        exec.open_session(cfg.clone(), Arc::new(Client))
            .await
            .is_err()
    );
    let exec = exec.with_live_credential();
    let mut session = exec.open_session(cfg, Arc::new(Client)).await.unwrap();
    assert!(
        launch(dir.path())["env"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "OPENROUTER_API_KEY")
    );
    assert!(
        launch(dir.path())["argv"]
            .as_array()
            .unwrap()
            .windows(4)
            .any(|v| v == ["--provider", "openrouter", "--model", "vendor/model"])
    );
    assert!(commands(dir.path()).iter().any(|v| v["type"] == "set_model"
        && v["provider"] == "openrouter"
        && v["modelId"] == "vendor/model"));
    session.close().await.unwrap();
}
#[test]
fn admission_rejects_ungranted_model_and_tools() {
    let dir = tempfile::tempdir().unwrap();
    let request = PiLaunchRequest {
        launcher: synthetic_pi::install(dir.path(), "normal"),
        working_dir: dir.path().into(),
        model: "vendor/model".into(),
        tools: BTreeSet::new(),
        credential: ChildEnvironment::new(),
    };
    let mut grant = PiGrant::default();
    assert!(admit(&grant, &request).is_err());
    let mut placeholder = request.clone();
    placeholder.model = "pi".into();
    placeholder
        .credential
        .insert("OPENROUTER_API_KEY", "test-key");
    assert!(admit(&grant, &placeholder).is_err());
    grant.live_credential = true;
    assert!(admit(&grant, &placeholder).is_ok());
    grant.allowed_models.insert("vendor/model".into());
    let mut request = request;
    request.tools.insert("bash".into());
    assert!(admit(&grant, &request).is_err());
    grant.allowed_tools.insert("bash".into());
    assert!(
        admit(&grant, &request)
            .unwrap()
            .argv
            .windows(2)
            .any(|v| v == ["--tools", "bash"])
    );
}
#[tokio::test]
async fn dialog_is_cancelled_and_fails_closed() {
    for scenario in ["dialog", "unknown_dialog"] {
        let dir = tempfile::tempdir().unwrap();
        let mut session = executor(dir.path(), scenario)
            .open_session(config(), Arc::new(Client))
            .await
            .unwrap();
        let sink = Sink::default();
        assert!(
            session
                .prompt(CancellationToken::new(), input(), &sink)
                .await
                .is_err()
        );
        assert!(
            sink.0
                .lock()
                .unwrap()
                .iter()
                .any(|event| matches!(event, AgentEvent::Warning(_)))
        );
        assert!(
            commands(dir.path())
                .iter()
                .any(|v| v["type"] == "extension_ui_response"
                    && v["id"] == "dialog-1"
                    && v["cancelled"] == true)
        );
    }
}
#[tokio::test]
async fn malformed_oversized_exit_and_handled_are_distinct() {
    for scenario in ["malformed", "oversized", "exit", "handled"] {
        let dir = tempfile::tempdir().unwrap();
        let mut session = executor(dir.path(), scenario)
            .open_session(config(), Arc::new(Client))
            .await
            .unwrap();
        let result = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await;
        if scenario == "handled" {
            assert_eq!(result.unwrap().stop_reason, "handled");
        } else {
            assert!(result.is_err(), "{scenario}");
        }
    }
}
struct CancelSink(CancellationToken);
impl EventSink for CancelSink {
    fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        self.0.cancel();
        Box::pin(async { Ok(()) })
    }
}
#[tokio::test]
async fn cancellation_sends_abort_and_kills_unresponsive_process_group() {
    let dir = tempfile::tempdir().unwrap();
    let mut session = executor(dir.path(), "cancel")
        .open_session(config(), Arc::new(Client))
        .await
        .unwrap();
    let pid = launch(dir.path())["pid"].as_u64().unwrap() as i32;
    let cancel = CancellationToken::new();
    assert!(matches!(
        session
            .prompt(cancel.clone(), input(), &CancelSink(cancel))
            .await,
        Err(AgentError::Cancelled)
    ));
    assert!(commands(dir.path()).iter().any(|v| v["type"] == "abort"));
    let pid = rustix::process::Pid::from_raw(pid).unwrap();
    assert!(rustix::process::test_kill_process(pid).is_err());
}

#[tokio::test]
async fn pi_auto_retry_succeeds_and_surfaces_final_cost() {
    let dir = tempfile::tempdir().unwrap();
    let mut session = executor(dir.path(), "retry_success")
        .open_session(config(), Arc::new(Client))
        .await
        .unwrap();
    let result = session
        .prompt(CancellationToken::new(), input(), &Sink::default())
        .await
        .unwrap();
    assert_eq!(result.result_text, "pong");
    let usage = result.usage.unwrap();
    assert_eq!(usage.cost_usd, Some(0.125));
    assert_eq!(usage.input_tokens, Some(456));
    assert_eq!(usage.output_tokens, Some(4));
}

#[tokio::test]
async fn pi_retry_failure_and_non_retried_error_are_sanitized() {
    for scenario in ["retry_failure", "error"] {
        let dir = tempfile::tempdir().unwrap();
        let mut session = executor(dir.path(), scenario)
            .open_session(config(), Arc::new(Client))
            .await
            .unwrap();
        let error = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap_err();
        assert!(matches!(error, AgentError::Transport { code: 429, .. }));
        let message = error.to_string();
        assert!(message.contains("provider_error_code=tpm_rate_limit_exceeded"));
        assert!(message.contains("retryable"));
        assert!(!message.contains("secret-token"));
    }
}
