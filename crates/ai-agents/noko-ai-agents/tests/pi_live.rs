#![cfg(unix)]

use noko_ai_agents::{
    core::*,
    driver::{
        pi_rpc::{
            ConfinedPiExecutor,
            policy::{PiGrant, PiLaunchRequest, admit},
        },
        proc::DEFAULT_KILL_GRACE,
    },
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use std::{
    collections::BTreeSet,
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
    text_events: AtomicUsize,
    cancel: Option<CancellationToken>,
    cancelled_at: Mutex<Option<Instant>>,
    abort_acknowledged: AtomicUsize,
}
impl EventSink for Sink {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.events.fetch_add(1, Ordering::Relaxed);
            if matches!(&event, AgentEvent::Warning(message) if message == "pi RPC abort acknowledged")
            {
                self.abort_acknowledged.fetch_add(1, Ordering::Relaxed);
            }
            if let AgentEvent::TextDelta(text) = event
                && !text.is_empty()
            {
                self.text_events.fetch_add(1, Ordering::Relaxed);
                if let Some(cancel) = &self.cancel {
                    *self.cancelled_at.lock().unwrap() = Some(Instant::now());
                    cancel.cancel();
                }
            }
            Ok(())
        })
    }
}

fn config(model: String, key: String) -> SessionConfig {
    let mut extra_env = ChildEnvironment::new();
    extra_env.insert("OPENROUTER_API_KEY", key);
    SessionConfig {
        vendor: Vendor::PiRpc,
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
async fn pi_live_smoke() {
    if std::env::var("NOKO_LIVE_PI").as_deref() != Ok("1") {
        println!("SKIPPED (NOKO_LIVE_PI is not 1)");
        return;
    }
    let key = match std::env::var("OPENROUTER_API_KEY") {
        Ok(key) if !key.is_empty() => key,
        _ => {
            println!("SKIPPED (OPENROUTER_API_KEY is absent)");
            return;
        }
    };
    assert_eq!(
        std::env::var("NOKO_LIVE_PI_BUDGET_GUARD").as_deref(),
        Ok("1"),
        "live execution requires the smoke script budget guard"
    );
    let model = std::env::var("NOKO_LIVE_PI_MODEL")
        .expect("live model must be selected by the smoke script");
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .unwrap();
    let evidence_dir = root.join("target/IMPL-07/evidence/P11-OR-PI-LIVE");
    let launcher = root.join("crates/ai-agents/noko-ai-agents/tests/live-launchers/pi-rpc.sh");
    let work = tempfile::tempdir().unwrap();
    let mut credential = ChildEnvironment::new();
    credential.insert("OPENROUTER_API_KEY", key.clone());
    let grant = PiGrant {
        allowed_models: BTreeSet::from([model.clone()]),
        allowed_tools: BTreeSet::new(),
        live_credential: true,
    };
    let plan = admit(
        &grant,
        &PiLaunchRequest {
            launcher: launcher.clone(),
            working_dir: work.path().into(),
            model: model.clone(),
            tools: BTreeSet::new(),
            credential,
        },
    )
    .expect("pi launch was not admitted");
    let executor = ConfinedPiExecutor::new(
        launcher,
        work.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
    .with_allowed_model(model.clone())
    .with_live_credential();
    let pid_file = evidence_dir.join("pi.pid");
    if pid_file.exists() {
        std::fs::remove_file(&pid_file).expect("remove stale launcher PID");
    }
    let started = Instant::now();
    let mut session = tokio::time::timeout(
        Duration::from_secs(120),
        executor.open_session(config(model.clone(), key.clone()), Arc::new(Deny)),
    )
    .await
    .expect("session setup timed out")
    .expect("session setup failed");
    let first_pid: i32 = std::fs::read_to_string(&pid_file)
        .expect("first launcher PID missing")
        .trim()
        .parse()
        .expect("invalid first launcher PID");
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
    let response_cost = result
        .usage
        .as_ref()
        .and_then(|usage| usage.cost_usd)
        .expect("pi did not report response cost");
    assert!(
        response_cost.is_finite() && (0.0..=0.50).contains(&response_cost),
        "response exceeded cost budget"
    );
    assert!(
        sink.text_events.load(Ordering::Relaxed) > 0,
        "no streamed text"
    );
    assert_eq!(result.stop_reason, "end_turn", "agent did not settle");
    session.close().await.expect("session close failed");
    let first_ms = started.elapsed().as_millis();

    // A pi session accepts one prompt; a new process is used for cancellation.
    std::fs::remove_file(&pid_file).expect("remove first launcher PID");
    let mut session = tokio::time::timeout(
        Duration::from_secs(120),
        executor.open_session(config(model.clone(), key), Arc::new(Deny)),
    )
    .await
    .expect("cancel session setup timed out")
    .expect("cancel session setup failed");
    let pid: i32 = std::fs::read_to_string(&pid_file)
        .expect("launcher PID missing")
        .trim()
        .parse()
        .expect("invalid launcher PID");
    assert_ne!(pid, first_pid, "launcher PID did not change");
    let group = rustix::process::Pid::from_raw(pid).expect("invalid process group");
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
        .expect("no streamed text before cancellation")
        .elapsed()
        .as_millis();
    assert!(
        cancellation_ms <= (2 * DEFAULT_KILL_GRACE + Duration::from_secs(1)).as_millis(),
        "cancellation exceeded shutdown grace"
    );
    assert!(
        matches!(
            rustix::process::test_kill_process_group(group),
            Err(rustix::io::Errno::SRCH)
        ),
        "process group survived cancellation"
    );
    session.close().await.expect("cancel session close failed");
    let evidence = serde_json::json!({
        "model": model,
        "argv": plan.argv,
        "first_prompt_ms": first_ms,
        "agent_settled": true,
        "cancel_prompt_ms": started.elapsed().as_millis(),
        "cancellation_ms": cancellation_ms,
        "abort_acknowledgement": cancel_sink.abort_acknowledged.load(Ordering::Relaxed) > 0,
        "per_response_cost_usd": response_cost,
        "first_event_count": sink.events.load(Ordering::Relaxed),
        "first_text_event_count": sink.text_events.load(Ordering::Relaxed),
        "cancel_event_count": cancel_sink.events.load(Ordering::Relaxed),
        "process_group_exited": true
    });
    std::fs::write(
        evidence_dir.join("result.json"),
        serde_json::to_vec_pretty(&evidence).unwrap(),
    )
    .expect("write live evidence");
}
