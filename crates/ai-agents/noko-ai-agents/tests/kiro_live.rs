#![cfg(unix)]

use noko_ai_agents::{
    core::*,
    driver::acp_external::{AcpBackend, ConfinedAcpExecutor},
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use std::{path::PathBuf, sync::Arc, time::Duration};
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
struct Sink;
impl EventSink for Sink {
    fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async { Ok(()) })
    }
}

// Run via kiro-live-smoke.sh. The trusted launcher may establish the operator's
// login environment and confinement before execing kiro-cli with the given argv.
#[tokio::test]
async fn kiro_live_smoke() {
    if std::env::var("NOKO_LIVE_KIRO").as_deref() != Ok("1") {
        println!("SKIPPED (NOKO_LIVE_KIRO is not 1)");
        return;
    }
    let launcher = PathBuf::from(
        std::env::var_os("NOKO_LIVE_KIRO_LAUNCHER")
            .expect("set NOKO_LIVE_KIRO_LAUNCHER to an absolute trusted Kiro launcher"),
    );
    let cwd = std::env::current_dir().unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Kiro,
        launcher,
        cwd,
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let config = SessionConfig {
        vendor: Vendor::KiroAcp,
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
    };
    let result = tokio::time::timeout(Duration::from_secs(120), async {
        let mut session = executor.open_session(config, Arc::new(Client)).await?;
        let result = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "Reply with OK.".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &Sink,
            )
            .await;
        session.close().await?;
        result
    })
    .await
    .expect("Kiro smoke timed out")
    .expect("Kiro smoke failed");
    assert!(
        !result.result_text.trim().is_empty(),
        "Kiro returned an empty response"
    );
}
