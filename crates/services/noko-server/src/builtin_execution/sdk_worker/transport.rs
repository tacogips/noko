//! Single-vendor HTTP execution for an already authorized text worker.
use super::{AuthorizedGrant, SdkWorkerKind, config::WorkerConfig, output::TextAccumulator};
use noko_ai_agents::{
    core::{
        AGENT_PROTOCOL_VERSION, AgentError, AgentEvent, ChildEnvironment, EnvMap,
        PermissionDecision, PermissionMode, PermissionOptionKind, PermissionPrompt, RetryPolicy,
        SessionConfig, ToolPolicyPreset, TurnInput, Vendor,
    },
    driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        anthropic::AnthropicDriver,
        gemini::GeminiDriver,
        httpturn::StreamingHttpTransport,
        openai::OpenAiDriver,
        pi_rpc::ConfinedPiExecutor,
    },
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_session::AdapterError;
use serde_json::Value;
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

const KEY: &str = "NOKO_SDK_WORKER_KEY";
const CLEANUP: Duration = Duration::from_secs(1);
fn failure() -> AdapterError {
    AdapterError("SDK worker execution failed".into())
}
fn agent_failure(error: AgentError) -> AdapterError {
    #[cfg(test)]
    eprintln!("SDK worker agent error: {error:?}");
    #[cfg(not(test))]
    let _ = error;
    failure()
}
struct GrantPermissions(BTreeSet<String>);
impl ClientHandle for GrantPermissions {
    fn allows_tool_kind(&self, kind: &str) -> bool {
        self.0.contains(kind)
    }
    fn request_permission(
        &self,
        _: CancellationToken,
        prompt: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async move {
            prompt
                .options
                .iter()
                .find(|option| option.kind == PermissionOptionKind::AllowOnce)
                .map_or(PermissionDecision::Cancelled, |option| {
                    PermissionDecision::Selected(option.id.clone())
                })
        })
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
    if cancel.is_cancelled() || host_timeout.is_zero() || !grant.models.contains(&config.model)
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
        SdkWorkerKind::Pi => {
            if config.system_prompt.is_some()
                || config.max_tokens.is_some()
                || grant.base_url.is_some()
            {
                return Err(failure());
            }
            let (launcher, cwd) = grant.acp_launcher.as_ref().ok_or_else(failure)?;
            let mut executor = ConfinedPiExecutor::new(launcher.clone(), cwd.clone(), clock)
                .map_err(|_| failure())?
                .with_allowed_model(config.model.clone())
                .with_allowed_tools(grant.allowed_tool_kinds.clone());
            if !grant.credential.expose_secret().is_empty() {
                executor = executor.with_live_credential();
            }
            (Vendor::PiRpc, Box::new(executor))
        }
        SdkWorkerKind::Cursor
        | SdkWorkerKind::Kiro
        | SdkWorkerKind::Muse
        | SdkWorkerKind::OpenCode => {
            if config.system_prompt.is_some()
                || config.max_tokens.is_some()
                || grant.base_url.is_some()
            {
                return Err(failure());
            }
            let (launcher, cwd) = grant.acp_launcher.as_ref().ok_or_else(failure)?;
            let executor = ConfinedAcpExecutor::new(
                match grant.kind {
                    SdkWorkerKind::Cursor => AcpBackend::Cursor,
                    SdkWorkerKind::Kiro => AcpBackend::Kiro,
                    SdkWorkerKind::Muse => AcpBackend::Muse,
                    SdkWorkerKind::OpenCode => AcpBackend::OpenCode,
                    _ => return Err(failure()),
                },
                launcher.clone(),
                cwd.clone(),
                clock,
            )
            .map_err(|_| failure())?;
            let executor = if grant.kind == SdkWorkerKind::OpenCode {
                executor.with_opencode_allowed_model(config.model.clone())
            } else if grant.kind == SdkWorkerKind::Muse {
                executor.with_muse_allowed_model(config.model.clone())
            } else {
                executor
            };
            (
                match grant.kind {
                    SdkWorkerKind::Cursor => Vendor::CursorAcp,
                    SdkWorkerKind::Kiro => Vendor::KiroAcp,
                    SdkWorkerKind::Muse => Vendor::MuseAcp,
                    SdkWorkerKind::OpenCode => Vendor::OpenCodeAcp,
                    _ => return Err(failure()),
                },
                Box::new(executor),
            )
        }
    };
    let mut env = EnvMap::new();
    if !matches!(
        vendor,
        Vendor::CursorAcp | Vendor::KiroAcp | Vendor::MuseAcp | Vendor::OpenCodeAcp | Vendor::PiRpc
    ) {
        env.insert(KEY.into(), grant.credential.expose_secret().into());
    }
    let mut extra_env = ChildEnvironment::new();
    if matches!(vendor, Vendor::OpenCodeAcp | Vendor::PiRpc)
        && !grant.credential.expose_secret().is_empty()
    {
        extra_env.insert("OPENROUTER_API_KEY", grant.credential.clone());
    }
    let session_config = SessionConfig {
        vendor,
        protocol_version: AGENT_PROTOCOL_VERSION.into(),
        model: Some(config.model.clone()),
        system_prompt: config.system_prompt,
        working_dir: None,
        executable: None,
        arguments: vec![],
        env,
        extra_env,
        base_url: grant.base_url.as_ref().map(ToString::to_string),
        provider_name: None,
        api_key_env: (!matches!(
            vendor,
            Vendor::CursorAcp
                | Vendor::KiroAcp
                | Vendor::MuseAcp
                | Vendor::OpenCodeAcp
                | Vendor::PiRpc
        ))
        .then(|| KEY.into()),
        effort: None,
        web_search: false,
        // ACP denies permission requests, but only the trusted launcher can
        // confine tools that do not request permission.
        tool_policy_preset: (!matches!(
            vendor,
            Vendor::CursorAcp
                | Vendor::KiroAcp
                | Vendor::MuseAcp
                | Vendor::OpenCodeAcp
                | Vendor::PiRpc
        ))
        .then_some(ToolPolicyPreset::NoTools),
        permissions: if vendor == Vendor::OpenCodeAcp {
            PermissionMode::Ask
        } else {
            PermissionMode::None
        },
        mcp_servers: vec![],
        vendor_session_id: None,
        session_reuse: false,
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
        _ = tokio::time::sleep_until(deadline) => {
            #[cfg(test)]
            eprintln!("SDK worker session setup exceeded host/grant deadline");
            return Err(failure());
        },
        result = driver.open_session(session_config, Arc::new(GrantPermissions(grant.allowed_tool_kinds.clone()))) => result.map_err(agent_failure)?,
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
        _ = tokio::time::sleep_until(deadline) => {
            #[cfg(test)]
            eprintln!("SDK worker prompt exceeded host/grant deadline");
            Err(failure())
        },
        result = session.prompt(turn_cancel.clone(), input, &sink) => result.map_err(agent_failure),
    };
    turn_cancel.cancel();
    let cleanup = tokio::time::timeout(CLEANUP, session.close()).await;
    if !matches!(cleanup, Ok(Ok(()))) || cancel.is_cancelled() {
        #[cfg(test)]
        eprintln!("SDK worker cleanup failed or request was cancelled: {cleanup:?}");
        return Err(failure());
    }
    let result = result?;
    if result.stop_reason != "end_turn" {
        return Err(failure());
    }
    let text = sink.0.into_inner().map_err(|_| failure())?;
    text.finish(grant.kind, &config.model, authorized, &Redactor::new())
}
