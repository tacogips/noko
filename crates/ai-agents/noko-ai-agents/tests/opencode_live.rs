#![cfg(unix)]

use noko_ai_agents::{
    core::*,
    driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        proc::DEFAULT_KILL_GRACE,
    },
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

struct Deny;
impl ClientHandle for Deny {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
}

#[derive(Default)]
struct Sink {
    events: AtomicUsize,
    cancel: Option<CancellationToken>,
    cancelled_at: Mutex<Option<Instant>>,
}
impl EventSink for Sink {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.events.fetch_add(1, Ordering::Relaxed);
            if matches!(event, AgentEvent::TextDelta(_))
                && let Some(cancel) = &self.cancel
            {
                *self.cancelled_at.lock().unwrap() = Some(Instant::now());
                cancel.cancel();
            }
            Ok(())
        })
    }
}

fn config(model: String, key: String) -> SessionConfig {
    let mut extra_env = ChildEnvironment::new();
    extra_env.insert("OPENROUTER_API_KEY", key);
    SessionConfig {
        vendor: Vendor::OpenCodeAcp,
        protocol_version: "1.0".into(),
        model: Some(model),
        system_prompt: None,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env: EnvMap::new(),
        extra_env,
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

fn input(prompt: &str) -> TurnInput {
    TurnInput {
        prompt: prompt.into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    }
}

#[tokio::test]
async fn opencode_live_smoke() {
    if std::env::var("NOKO_LIVE_OPENCODE").as_deref() != Ok("1") {
        println!("SKIPPED (NOKO_LIVE_OPENCODE is not 1)");
        return;
    }
    let key = match std::env::var("OPENROUTER_API_KEY") {
        Ok(key) if !key.is_empty() => key,
        _ => {
            println!("SKIPPED (OPENROUTER_API_KEY is absent)");
            return;
        }
    };
    // ACP exposes no per-response usage.cost; the script brackets the run with
    // OpenRouter key usage reads and selects a free model by default.
    assert!(
        std::env::var("NOKO_LIVE_OPENCODE_BUDGET_GUARD").as_deref() == Ok("1"),
        "live execution requires the smoke script budget guard"
    );
    let model = std::env::var("NOKO_LIVE_OPENCODE_MODEL")
        .expect("live model must be selected by the smoke script");
    let parts: Vec<_> = model.split('/').collect();
    assert!(
        parts.len() >= 3
            && parts[0] == "openrouter"
            && parts.iter().all(|part| !part.is_empty()
                && part
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"-._:~".contains(&c))),
        "invalid live model id"
    );
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .unwrap();
    let launcher =
        root.join("crates/ai-agents/noko-ai-agents/tests/live-launchers/opencode-acp.sh");
    let work = tempfile::tempdir().unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::OpenCode,
        launcher,
        work.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
    .with_opencode_allowed_model(model.clone());

    let started = Instant::now();
    let mut session = tokio::time::timeout(
        Duration::from_secs(120),
        executor.open_session(config(model.clone(), key.clone()), Arc::new(Deny)),
    )
    .await
    .expect("session setup timed out")
    .expect("session setup failed");
    let sink = Sink::default();
    let result = tokio::time::timeout(
        Duration::from_secs(120),
        session.prompt(
            CancellationToken::new(),
            input("Reply with the single word noko"),
            &sink,
        ),
    )
    .await
    .expect("prompt timed out")
    .expect("prompt failed");
    assert!(!result.result_text.trim().is_empty(), "empty response");
    let first_end_turn = result.stop_reason == "end_turn";
    assert!(first_end_turn, "first prompt did not terminate cleanly");
    session.close().await.expect("session close failed");
    let first_ms = started.elapsed().as_millis();

    // ACP sessions accept one prompt, so cancellation uses a fresh session.
    let mut session = tokio::time::timeout(
        Duration::from_secs(120),
        executor.open_session(config(model.clone(), key), Arc::new(Deny)),
    )
    .await
    .expect("cancel session setup timed out")
    .expect("cancel session setup failed");
    let cancel = CancellationToken::new();
    let cancel_sink = Sink {
        cancel: Some(cancel.clone()),
        ..Sink::default()
    };
    let started = Instant::now();
    let result = tokio::time::timeout(
        Duration::from_secs(120),
        session.prompt(
            cancel,
            input("Write a long numbered list of the integers from one to one thousand."),
            &cancel_sink,
        ),
    )
    .await
    .expect("cancel prompt timed out");
    assert!(
        matches!(result, Err(AgentError::Cancelled)),
        "prompt did not cancel"
    );
    let cancellation_ms = cancel_sink
        .cancelled_at
        .lock()
        .unwrap()
        .expect("no streaming event before cancellation")
        .elapsed()
        .as_millis();
    // Allow one second beyond the driver's process termination grace for scheduling.
    let cancellation_bound = DEFAULT_KILL_GRACE + Duration::from_secs(1);
    assert!(
        cancellation_ms <= cancellation_bound.as_millis(),
        "cancellation exceeded the shutdown grace"
    );
    session.close().await.expect("cancel session close failed");
    let evidence = json!({"model": model, "first_prompt_ms": first_ms, "first_prompt_end_turn": first_end_turn, "cancel_prompt_ms": started.elapsed().as_millis(), "cancellation_ms": cancellation_ms, "first_event_count": sink.events.load(Ordering::Relaxed), "cancel_event_count": cancel_sink.events.load(Ordering::Relaxed)});
    std::fs::write(
        root.join("target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/result.json"),
        serde_json::to_vec_pretty(&evidence).unwrap(),
    )
    .expect("write live evidence");
}
