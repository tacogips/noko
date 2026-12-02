//! Fail-closed construction of monitored agent routes.

use std::{
    collections::BTreeMap, future::Future, path::PathBuf, pin::Pin, sync::Arc, time::Duration,
};

use noko_acp::{
    client::ClientHandler,
    wire::{AcpError, ErrorCode},
};
use noko_ai_agents::{
    agent::AgentConfig,
    core::{AuthCoordinationPolicy, ChildEnvironment, PermissionMode, RetryPolicy, SessionConfig},
    executor::Executor,
    inproc::HostOptions,
};
use noko_clock::Clock;
use noko_redact::Redactor;
use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredKind};
use noko_session::{AdapterError, NodePayload, ToolPolicy, ToolPolicyPreset};
use noko_workflow::{instance::Backend, model::policy::resolve_stall_recovery};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use crate::{AgentAdapter, AgentBackend, AgentHostConfig};

/// Maps each authored backend to the corresponding trusted adapter backend.
#[must_use]
pub fn agent_backend(backend: &Backend) -> AgentBackend {
    match backend {
        Backend::CodexAgent => AgentBackend::Codex,
        Backend::ClaudeCodeAgent => AgentBackend::ClaudeCode,
        Backend::CursorCliAgent => AgentBackend::CursorAcp,
        Backend::KiroAcpAgent => AgentBackend::KiroAcp,
        Backend::OpenAi => AgentBackend::OpenAi,
        Backend::Anthropic => AgentBackend::Anthropic,
        Backend::Gemini => AgentBackend::Gemini,
        Backend::Cursor => AgentBackend::CursorSdk,
    }
}

/// Denies permission requests and rejects all other unsolicited requests.
pub struct DenyPermissionClient;
impl ClientHandler for DenyPermissionClient {
    fn handle_request<'a>(
        &'a self,
        _cancel: CancellationToken,
        method: &'a str,
        _params: Value,
    ) -> Pin<Box<dyn Future<Output = Result<Value, AcpError>> + Send + 'a>> {
        Box::pin(async move {
            if method == "session/request_permission" {
                Ok(json!({"outcome":{"outcome":"cancelled"}}))
            } else {
                Err(AcpError::new(
                    ErrorCode::MethodNotFound,
                    format!("method not found: {method}"),
                ))
            }
        })
    }
}

/// Trusted dependencies for constructing an agent route.
pub struct AgentRouteHost {
    pub executor: Arc<dyn Executor>,
    pub env: BTreeMap<String, String>,
    pub working_dir: PathBuf,
    pub clock: Arc<dyn Clock>,
    pub default_deadline: Duration,
    pub cleanup_timeout: Duration,
    pub teardown_timeout: Duration,
    /// Vendor session to resume only for the bound workflow node.
    pub resume_vendor_session: Option<(noko_workflow::model::NodeId, String)>,
}

/// Validates an authored agent payload and binds it to the trusted host.
pub fn agent_route(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
) -> Result<MonitoredConfig, AdapterError> {
    const KEYS: &[&str] = &[
        "id",
        "description",
        "nodeType",
        "executionBackend",
        "model",
        "prompt",
        "promptTemplate",
        "systemPrompt",
        "systemPromptTemplate",
        "timeoutMs",
        "baseURL",
        "apiKeyEnvironment",
        "requiredEnvironment",
    ];
    for key in payload.keys() {
        if !KEYS.contains(&key.as_str()) {
            return Err(AdapterError(format!(
                "unsupported agent payload field {key}"
            )));
        }
    }
    if payload
        .get("nodeType")
        .is_some_and(|v| v.as_str() != Some("agent"))
    {
        return Err(AdapterError("invalid agent nodeType".into()));
    }
    if !host.working_dir.is_absolute() {
        return Err(AdapterError("absolute working directory required".into()));
    }
    let backend: Backend = serde_json::from_value(
        payload
            .get("executionBackend")
            .cloned()
            .ok_or_else(|| AdapterError("agent executionBackend required".into()))?,
    )
    .map_err(|_| AdapterError("invalid agent executionBackend".into()))?;
    if backend == Backend::Cursor {
        return Err(AdapterError("Cursor SDK backend is unavailable".into()));
    }
    let backend = agent_backend(&backend);
    for key in [
        "prompt",
        "promptTemplate",
        "systemPrompt",
        "systemPromptTemplate",
    ] {
        if payload
            .get(key)
            .and_then(Value::as_str)
            .is_some_and(|v| v.contains("{{"))
        {
            return Err(AdapterError(
                "agent prompt templates require rendering".into(),
            ));
        }
    }
    let prompt = payload
        .get("prompt")
        .or_else(|| payload.get("promptTemplate"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| AdapterError("agent prompt required".into()))?;
    if let Some(required) = payload.get("requiredEnvironment") {
        let names = required
            .as_array()
            .ok_or_else(|| AdapterError("invalid requiredEnvironment".into()))?;
        for name in names {
            let name = name
                .as_str()
                .ok_or_else(|| AdapterError("invalid requiredEnvironment".into()))?;
            if !host.env.contains_key(name) {
                return Err(AdapterError(format!(
                    "required environment missing: {name}"
                )));
            }
        }
    }
    let optional = |name: &str| -> Result<Option<String>, AdapterError> {
        payload
            .get(name)
            .map(|v| {
                v.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| AdapterError(format!("invalid agent {name}")))
            })
            .transpose()
    };
    if backend == AgentBackend::KiroAcp && resume_session_for_node(host, payload).is_some() {
        return Err(AdapterError(
            "Kiro ACP session resume is unsupported".into(),
        ));
    }
    let system_prompt = optional("systemPrompt")?.or(optional("systemPromptTemplate")?);
    let vendor = backend.vendor();
    let default_config = SessionConfig {
        vendor,
        protocol_version: "1.0".into(),
        model: optional("model")?,
        system_prompt,
        working_dir: Some(host.working_dir.clone()),
        executable: None,
        arguments: vec![],
        env: host.env.clone(),
        extra_env: ChildEnvironment::new(),
        base_url: optional("baseURL")?,
        provider_name: None,
        api_key_env: optional("apiKeyEnvironment")?,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::Ask,
        mcp_servers: vec![],
        vendor_session_id: resume_session_for_node(host, payload),
        retry: RetryPolicy {
            max_attempts: 1,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        cursor_api: None,
        codex_auth_coordination: AuthCoordinationPolicy::default(),
    };
    let deadline = payload
        .get("timeoutMs")
        .and_then(Value::as_u64)
        .filter(|v| (1..=86_400_000).contains(v))
        .map(Duration::from_millis)
        .unwrap_or(host.default_deadline);
    let adapter = AgentAdapter::new(AgentHostConfig {
        backend,
        executor: host.executor.clone(),
        handler: Arc::new(DenyPermissionClient),
        options: HostOptions {
            env: host.env.clone(),
            agent_config: AgentConfig {
                default_vendor: vendor,
                default_config,
                permission_cancel_grace: Duration::from_millis(250),
            },
            pipe_capacity: 65536,
            clock: host.clock.clone(),
            decorator: None,
        },
        cancel: CancellationToken::new(),
        deadline,
        cleanup_timeout: host.cleanup_timeout,
        redactor: Redactor::new(),
    })?;
    Ok(MonitoredConfig {
        kind: MonitoredKind::Agent {
            adapter: Arc::new(adapter),
            force_read_only: false,
        },
        payload: NodePayload {
            input: json!({"prompt": prompt}),
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::Default,
            },
        },
        stall: resolve_stall_recovery(None, None, None, None),
        deadline: None,
        teardown_timeout: host.teardown_timeout,
    })
}

fn resume_session_for_node(host: &AgentRouteHost, payload: &Map<String, Value>) -> Option<String> {
    host.resume_vendor_session
        .as_ref()
        .and_then(|(node, session)| {
            (payload.get("id").and_then(Value::as_str) == Some(node.as_str()))
                .then(|| session.clone())
        })
}

#[cfg(test)]
mod resume_tests {
    use super::*;
    use noko_ai_agents::executor::ScriptedExecutor;
    use noko_clock::SystemClock;
    use noko_workflow::model::NodeId;

    #[test]
    fn agent_route_resumes_vendor_session_for_bound_node_only() {
        let host = AgentRouteHost {
            executor: Arc::new(ScriptedExecutor::default()),
            env: BTreeMap::new(),
            working_dir: PathBuf::from("/tmp"),
            clock: Arc::new(SystemClock),
            default_deadline: Duration::from_secs(1),
            cleanup_timeout: Duration::from_secs(1),
            teardown_timeout: Duration::from_secs(1),
            resume_vendor_session: Some((NodeId::new("bound").unwrap(), "vendor-1".into())),
        };
        for (id, expected) in [
            (Some("bound"), Some("vendor-1")),
            (Some("other"), None),
            (None, None),
        ] {
            let mut payload = Map::new();
            if let Some(id) = id {
                payload.insert("id".into(), json!(id));
            }
            assert_eq!(
                resume_session_for_node(&host, &payload).as_deref(),
                expected
            );
        }
    }
}
