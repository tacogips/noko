//! Single-vendor HTTP execution for an already authorized text worker.
use super::{AuthorizedGrant, SdkWorkerKind, config::WorkerConfig, output::TextAccumulator};
use noko_ai_agents::{
    core::{
        AGENT_PROTOCOL_VERSION, AgentError, AgentEvent, EnvMap, PermissionDecision, PermissionMode,
        PermissionPrompt, RetryPolicy, SessionConfig, ToolPolicyPreset, TurnInput, Vendor,
    },
    driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        anthropic::AnthropicDriver,
        gemini::GeminiDriver,
        httpturn::StreamingHttpTransport,
        openai::OpenAiDriver,
    },
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_session::AdapterError;
use serde_json::Value;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const KEY: &str = "NOKO_SDK_WORKER_KEY";
const CLEANUP: Duration = Duration::from_secs(1);
fn failure() -> AdapterError {
    AdapterError("SDK worker execution failed".into())
}
struct NoPermissions;
impl ClientHandle for NoPermissions {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
}
struct BoundedSink(Mutex<TextAccumulator>);
impl EventSink for BoundedSink {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            if let AgentEvent::TextDelta(text) = event {
                self.0
                    .lock()
                    .map_err(|_| AgentError::Internal("output unavailable".into()))?
                    .push(&text)
                    .map_err(|_| AgentError::InvalidParams("output limit exceeded".into()))?;
            }
            Ok(())
        })
    }
}
/// Executes exactly the vendor and authority in the grant; Cursor requires a separate mapping.
pub async fn execute(
    authorized: &AuthorizedGrant<'_>,
    config: WorkerConfig,
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
    cancel: CancellationToken,
    host_timeout: Duration,
) -> Result<Value, AdapterError> {
    let grant = authorized.0;
    if cancel.is_cancelled() || host_timeout.is_zero() || (grant.kind != SdkWorkerKind::Cursor && !grant.models.contains(&config.model))
        || config.prompt.len().checked_add(config.system_prompt.as_ref().map_or(0, String::len)).is_none_or(|n| n > grant.max_prompt_bytes)
        || config.prompt.trim().is_empty()
        || config.max_tokens.is_some_and(|n| n == 0 || n > grant.max_tokens_ceiling)
        // Gemini embeds the model in a URL path; forbid path/query substitution.
        || (grant.kind == SdkWorkerKind::Gemini && !config.model.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)))
    {
        return Err(failure());
    }
    let max = config.max_tokens.unwrap_or(grant.max_tokens_ceiling);
    let (vendor, driver): (Vendor, Box<dyn Executor>) = match grant.kind {
        SdkWorkerKind::Codex => (
            Vendor::OpenAi,
            Box::new(OpenAiDriver::for_text_worker(transport, clock, max)),
        ),
        SdkWorkerKind::Claude => (
            Vendor::Anthropic,
            Box::new(AnthropicDriver::for_text_worker(transport, clock, max)),
        ),
        SdkWorkerKind::Gemini => (
            Vendor::Gemini,
            Box::new(GeminiDriver::for_text_worker(transport, clock, max)),
        ),
        SdkWorkerKind::Cursor => {
            if config.system_prompt.is_some()
                || config.max_tokens.is_some()
                || !config.model.is_empty()
                || grant.base_url.is_some()
            {
                return Err(failure());
            }
            let (launcher, cwd) = grant.cursor_launcher.as_ref().ok_or_else(failure)?;
            (
                Vendor::CursorAcp,
                Box::new(
                    ConfinedAcpExecutor::new(
                        AcpBackend::Cursor,
                        launcher.clone(),
                        cwd.clone(),
                        clock,
                    )
                    .map_err(|_| failure())?,
                ),
            )
        }
    };
    let mut env = EnvMap::new();
    if vendor != Vendor::CursorAcp {
        env.insert(KEY.into(), grant.credential.expose_secret().into());
    }
    let session_config = SessionConfig {
        vendor,
        protocol_version: AGENT_PROTOCOL_VERSION.into(),
        model: (vendor != Vendor::CursorAcp).then(|| config.model.clone()),
        system_prompt: config.system_prompt,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env,
        extra_env: Default::default(),
        base_url: grant.base_url.as_ref().map(ToString::to_string),
        provider_name: None,
        api_key_env: (vendor != Vendor::CursorAcp).then(|| KEY.into()),
        effort: None,
        web_search: false,
        // ACP denies permission requests, but only the trusted launcher can
        // confine tools that do not request permission.
        tool_policy_preset: (vendor != Vendor::CursorAcp).then_some(ToolPolicyPreset::NoTools),
        permissions: PermissionMode::None,
        mcp_servers: vec![],
        vendor_session_id: None,
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: Default::default(),
    };
    let deadline = tokio::time::Instant::now() + grant.timeout.min(host_timeout);
    let mut session = tokio::select! { biased;
        () = cancel.cancelled() => return Err(failure()),
        _ = tokio::time::sleep_until(deadline) => return Err(failure()),
        result = driver.open_session(session_config, Arc::new(NoPermissions)) => result.map_err(|_| failure())?,
    };
    let turn_cancel = cancel.child_token();
    let sink = BoundedSink(Mutex::new(TextAccumulator::new(grant.max_output_bytes)));
    let input = TurnInput {
        prompt: config.prompt,
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    let result = tokio::select! { biased;
        () = cancel.cancelled() => Err(failure()),
        _ = tokio::time::sleep_until(deadline) => Err(failure()),
        result = session.prompt(turn_cancel.clone(), input, &sink) => result.map_err(|_| failure()),
    };
    turn_cancel.cancel();
    let cleanup = tokio::time::timeout(CLEANUP, session.close()).await;
    if !matches!(cleanup, Ok(Ok(()))) || cancel.is_cancelled() {
        return Err(failure());
    }
    let result = result?;
    if result.stop_reason != "end_turn" {
        return Err(failure());
    }
    let text = sink.0.into_inner().map_err(|_| failure())?;
    text.finish(grant.kind, &config.model, authorized, &Redactor::new())
}
