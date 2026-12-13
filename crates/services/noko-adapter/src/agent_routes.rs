//! Fail-closed construction of monitored agent routes.

mod antigravity;
pub(crate) mod prompt;
mod rendering;
mod session_reuse;
mod tool_grant;
mod typed;
mod vendor_options;
pub use prompt::StepPromptContext;
pub use session_reuse::VendorSessions;
pub use tool_grant::ToolKindGrant;

use std::{
    collections::BTreeMap, future::Future, path::PathBuf, pin::Pin, sync::Arc, time::Duration,
};

use noko_acp::{
    client::ClientHandler,
    wire::{AcpError, ErrorCode},
};
use noko_ai_agents::{
    agent::AgentConfig,
    core::{
        AuthCoordinationPolicy, ChildEnvironment, Effort, PermissionMode, RetryPolicy,
        SessionConfig,
    },
    executor::Executor,
};
use noko_clock::Clock;
use noko_runner::{
    dispatch::MonitoredNodeAdapter,
    runner::dispatch::{MonitoredConfig, MonitoredKind},
};
use noko_session::{AdapterError, NodePayload, ToolPolicy, ToolPolicyPreset};
use noko_workflow::{instance::Backend, model::policy::resolve_stall_recovery};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use crate::AgentBackend;

/// Maps each authored backend to the corresponding trusted adapter backend.
#[must_use]
pub fn agent_backend(backend: &Backend) -> AgentBackend {
    match backend {
        Backend::CodexAgent => AgentBackend::Codex,
        Backend::ClaudeCodeAgent => AgentBackend::ClaudeCode,
        Backend::CursorCliAgent => AgentBackend::CursorAcp,
        Backend::KiroAcpAgent => AgentBackend::KiroAcp,
        Backend::MuseAcpAgent => AgentBackend::MuseAcp,
        Backend::OpenCodeAcpAgent => AgentBackend::OpenCodeAcp,
        Backend::PiRpcAgent => AgentBackend::PiRpc,
        Backend::AntigravityAgent => AgentBackend::Antigravity,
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
    /// Authority issued by the host for particular validated workflow nodes.
    pub tool_kind_grants: BTreeMap<noko_workflow::model::NodeId, ToolKindGrant>,
    /// Vendor conversations that steps with `sessionPolicy` mode reuse continue.
    pub sessions: Arc<VendorSessions>,
}

/// Binds a payload that has no workflow context, as on the remote worker.
///
/// Unresolved prompt placeholders are rejected.
pub fn agent_route(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
) -> Result<MonitoredConfig, AdapterError> {
    build_route(host, payload, None, None)
}

/// Validates an authored agent payload and binds its templates to one step.
///
/// Prompts are composed again at dispatch with the step's input. A
/// `replacement` receives the composed prompts instead of the vendor backend.
pub fn agent_route_for_step(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
    context: StepPromptContext,
    replacement: Option<Arc<dyn MonitoredNodeAdapter>>,
) -> Result<MonitoredConfig, AdapterError> {
    build_route(host, payload, Some(context), replacement)
}

fn build_route(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
    context: Option<StepPromptContext>,
    replacement: Option<Arc<dyn MonitoredNodeAdapter>>,
) -> Result<MonitoredConfig, AdapterError> {
    const KEYS: &[&str] = &[
        "id",
        "description",
        "nodeType",
        "executionBackend",
        "model",
        "modelFreeze",
        "effort",
        "prompt",
        "promptTemplate",
        "systemPrompt",
        "systemPromptTemplate",
        "sessionStartPromptTemplate",
        "includeRuntimeVariablesInPrompt",
        "promptMaxBytes",
        // Mode reuse continues a vendor session of the run; see `session_reuse`.
        "sessionPolicy",
        "memories",
        // Descriptive input contract; it does not change dispatch.
        "input",
        "timeoutMs",
        "baseURL",
        "apiKeyEnvironment",
        "requiredEnvironment",
        "agentSandbox",
        "agentToolPolicy",
        "output",
        "promptVariants",
        "variables",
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
        .is_some_and(|v| !v.is_null() && v.as_str() != Some("agent"))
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
    let session = session_reuse::SessionPolicy::parse(payload)?;
    // A step that reuses a session sends only its prompt, never the session
    // start prompt, as Riela does even for the first turn.
    let mut composing = payload.clone();
    if session.reuse {
        composing.remove("sessionStartPromptTemplate");
    }
    let payload = &composing;
    let composed = match &context {
        Some(context) => prompt::compose(payload, context, None)?,
        None => prompt::precomposed(payload)?,
    };
    let schema = match payload.get("output") {
        None => None,
        Some(value) => {
            let output = value
                .as_object()
                .ok_or_else(|| AdapterError("invalid agent output".into()))?;
            for key in output.keys() {
                // The description is documentation; validation runs once.
                if !matches!(
                    key.as_str(),
                    "jsonSchema" | "description" | "maxValidationAttempts"
                ) {
                    return Err(AdapterError(format!(
                        "unsupported agent output field {key}"
                    )));
                }
            }
            match output.get("jsonSchema") {
                Some(schema) => {
                    noko_workflow::validate::validate_output_schema(schema)
                        .map_err(|_| AdapterError("invalid agent output jsonSchema".into()))?;
                    Some(schema.clone())
                }
                None => None,
            }
        }
    };
    let effort = match payload.get("effort") {
        None | Some(Value::Null) => None,
        Some(value) => {
            let effort = match value.as_str() {
                Some("low") => Effort::Low,
                Some("medium") => Effort::Medium,
                Some("high") => Effort::High,
                Some("xhigh") => Effort::XHigh,
                _ => return Err(AdapterError("invalid agent effort".into())),
            };
            if matches!(
                backend,
                AgentBackend::KiroAcp
                    | AgentBackend::MuseAcp
                    | AgentBackend::OpenCodeAcp
                    | AgentBackend::PiRpc
            ) {
                return Err(AdapterError("unsupported agent effort for backend".into()));
            }
            Some(effort)
        }
    };
    let sandbox_arguments =
        vendor_options::sandbox_arguments(backend, payload.get("agentSandbox"))?;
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
    if backend == AgentBackend::PiRpc && resume_session_for_node(host, payload).is_some() {
        return Err(AdapterError("Pi RPC session resume is unsupported".into()));
    }
    if backend == AgentBackend::OpenCodeAcp && resume_session_for_node(host, payload).is_some() {
        return Err(AdapterError(
            "OpenCode ACP session resume is unsupported".into(),
        ));
    }
    let vendor = backend.vendor();
    let mut model = optional("model")?;
    let mut effort = effort;
    let mut executable = None;
    let mut arguments = sandbox_arguments;
    let tool_policy_preset = if backend == AgentBackend::Antigravity {
        // Effort travels as an argument, and presets cannot be enforced.
        let options = antigravity::options(payload, effort.take(), arguments)?;
        executable = options.executable;
        arguments = options.arguments;
        None
    } else {
        agent_tool_preset(payload.get("agentToolPolicy"))?
    };
    if backend == AgentBackend::CursorAcp
        && let Some(requested) = effort.take()
    {
        model = model.map(|model| vendor_options::cursor_model(&model, requested));
    }
    let default_config = SessionConfig {
        vendor,
        protocol_version: "1.0".into(),
        model,
        system_prompt: composed.system_prompt.clone(),
        working_dir: Some(host.working_dir.clone()),
        executable,
        arguments,
        env: host.env.clone(),
        extra_env: ChildEnvironment::new(),
        base_url: optional("baseURL")?,
        provider_name: None,
        api_key_env: optional("apiKeyEnvironment")?,
        effort,
        web_search: tool_policy_preset == Some(noko_ai_agents::core::ToolPolicyPreset::WebSearch),
        tool_policy_preset,
        permissions: PermissionMode::Ask,
        mcp_servers: vec![],
        vendor_session_id: resume_session_for_node(host, payload),
        session_reuse: session.reuse || context.as_ref().is_some_and(|c| c.session_consumed),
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
    let binding = rendering::BackendBinding {
        backend,
        executor: host.executor.clone(),
        env: host.env.clone(),
        agent_config: AgentConfig {
            default_vendor: vendor,
            default_config,
            permission_cancel_grace: Duration::from_millis(250),
            allowed_tool_kinds: granted_tool_kinds(host, payload, tool_policy_preset),
        },
        clock: host.clock.clone(),
        deadline,
        cleanup_timeout: host.cleanup_timeout,
    };
    // Reject an invalid backend configuration before any session exists.
    binding.adapter(composed.system_prompt.clone(), None)?;
    let adapter: Arc<dyn MonitoredNodeAdapter> = Arc::new(rendering::RenderingAgent {
        binding,
        source: context.map(|context| rendering::PromptSource {
            payload: payload.clone(),
            context,
        }),
        replacement,
        session,
        sessions: host.sessions.clone(),
    });
    let adapter: Arc<dyn MonitoredNodeAdapter> = match schema {
        Some(schema) => Arc::new(typed::TypedAgent {
            inner: adapter,
            schema,
        }),
        None => adapter,
    };
    Ok(MonitoredConfig {
        kind: MonitoredKind::Agent {
            adapter,
            force_read_only: false,
        },
        payload: NodePayload {
            input: rendering::node_payload_input(&composed),
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::Default,
            },
        },
        stall: resolve_stall_recovery(None, None, None, None),
        deadline: None,
        teardown_timeout: host.teardown_timeout,
    })
}

fn granted_tool_kinds(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
    preset: Option<noko_ai_agents::core::ToolPolicyPreset>,
) -> std::collections::BTreeSet<String> {
    if preset != Some(noko_ai_agents::core::ToolPolicyPreset::ShellReadonly) {
        return Default::default();
    }
    payload
        .get("id")
        .and_then(Value::as_str)
        .and_then(|id| noko_workflow::model::NodeId::new(id).ok())
        .and_then(|id| host.tool_kind_grants.get(&id))
        .map(|grant| grant.kinds().clone())
        .unwrap_or_default()
}

fn agent_tool_preset(
    value: Option<&Value>,
) -> Result<Option<noko_ai_agents::core::ToolPolicyPreset>, AdapterError> {
    use noko_ai_agents::core::ToolPolicyPreset as AgentPreset;
    use noko_workflow::model::{AgentToolPolicy, ToolMode, ToolPreset};
    let Some(value) = value else { return Ok(None) };
    let policy: AgentToolPolicy = serde_json::from_value(value.clone())
        .map_err(|_| AdapterError("invalid agentToolPolicy".into()))?;
    if policy.mode == Some(ToolMode::BackendArguments)
        || !policy.additional_arguments.is_empty()
        || !policy.codex_arguments.is_empty()
        || !policy.claude_arguments.is_empty()
        || !policy.cursor_arguments.is_empty()
        || !policy.antigravity_arguments.is_empty()
    {
        return Err(AdapterError("unsupported agentToolPolicy arguments".into()));
    }
    Ok(policy.preset.map(|preset| match preset {
        ToolPreset::None => AgentPreset::NoTools,
        ToolPreset::WebSearch => AgentPreset::WebSearch,
        ToolPreset::ShellReadonly => AgentPreset::ShellReadonly,
    }))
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

    fn host() -> AgentRouteHost {
        AgentRouteHost {
            executor: Arc::new(ScriptedExecutor::default()),
            env: BTreeMap::new(),
            working_dir: PathBuf::from("/tmp"),
            clock: Arc::new(SystemClock),
            default_deadline: Duration::from_secs(1),
            cleanup_timeout: Duration::from_secs(1),
            teardown_timeout: Duration::from_secs(1),
            resume_vendor_session: None,
            tool_kind_grants: Default::default(),
            sessions: Default::default(),
        }
    }

    fn route(value: Value) -> Result<MonitoredConfig, AdapterError> {
        agent_route(&host(), value.as_object().unwrap())
    }

    fn route_for_role(payload: &Map<String, Value>, role: &str) -> MonitoredConfig {
        let context = StepPromptContext {
            node_kind: role.into(),
            ..Default::default()
        };
        agent_route_for_step(&host(), payload, context, None).unwrap()
    }

    #[test]
    fn shared_agent_prompt_renders_selected_step_role() {
        let payload = json!({"executionBackend":"codex-agent", "promptTemplate":"Role: {{nodeKind}}", "variables":{"nodeKind":"untrusted"}});
        let payload = payload.as_object().unwrap();
        for (role, expected) in [("manager", "manager"), ("worker", "worker"), ("", "task")] {
            let route = route_for_role(payload, role);
            assert_eq!(route.payload.input["prompt"], format!("Role: {expected}"));
        }
    }

    #[test]
    fn tool_presets_reach_session_configuration() {
        use noko_ai_agents::core::ToolPolicyPreset as AgentPreset;
        for (input, expected) in [
            ("none", AgentPreset::NoTools),
            ("web-search", AgentPreset::WebSearch),
            ("shell-readonly", AgentPreset::ShellReadonly),
        ] {
            let policy = json!({"preset": input});
            assert_eq!(agent_tool_preset(Some(&policy)).unwrap(), Some(expected));
            assert!(route(json!({"executionBackend":"codex-agent", "prompt":"hello", "agentToolPolicy":policy})).is_ok());
        }
        assert!(agent_tool_preset(Some(&json!({"preset":"unknown"}))).is_err());
    }

    #[test]
    fn tool_authority_requires_host_grant_matching_node_and_preset() {
        let mut host = host();
        let payload = json!({"id":"agent"}).as_object().unwrap().clone();
        let preset = Some(noko_ai_agents::core::ToolPolicyPreset::ShellReadonly);
        assert!(granted_tool_kinds(&host, &payload, preset).is_empty());
        host.tool_kind_grants.insert(
            NodeId::new("agent").unwrap(),
            ToolKindGrant::readonly(["read".into()]).unwrap(),
        );
        assert_eq!(
            granted_tool_kinds(&host, &payload, preset),
            ["read".into()].into()
        );
        assert!(granted_tool_kinds(&host, &payload, None).is_empty());
        let other = json!({"id":"other"}).as_object().unwrap().clone();
        assert!(granted_tool_kinds(&host, &other, preset).is_empty());
    }

    #[test]
    fn variables_bind_prompt_and_invalid_values_fail() {
        let payload = json!({"executionBackend":"codex-agent", "promptTemplate":"Hello {{ name }} {{nested}} {{absent}}", "variables":{"name":"{{ other }}", "nested":{"a":1}}});
        let result = route_for_role(payload.as_object().unwrap(), "");
        assert_eq!(
            result.payload.input["prompt"],
            "Hello {{ other }} {\"a\":1}"
        );
        assert!(
            agent_route_for_step(
                &host(),
                json!({"executionBackend":"codex-agent", "prompt":"hello", "variables":[]})
                    .as_object()
                    .unwrap(),
                StepPromptContext::default(),
                None,
            )
            .is_err()
        );
    }

    #[test]
    fn riela_payload_fields_are_accepted_and_effort_is_checked() {
        let payload = json!({"executionBackend":"codex-agent", "prompt":"hello", "modelFreeze":false, "effort":"high", "sessionPolicy":{"mode":"reuse"}, "input":{"description":"d"}, "output":{"description":"d", "maxValidationAttempts":3}});
        assert!(route(payload).is_ok());
        let cursor =
            json!({"executionBackend":"cursor-cli-agent", "prompt":"hello", "effort":"high"});
        assert!(route(cursor).is_ok());
        for (backend, effort) in [("codex-agent", "extreme"), ("kiro-acp-agent", "high")] {
            assert!(
                route(json!({"executionBackend":backend, "prompt":"hello", "effort":effort}))
                    .is_err()
            );
        }
    }

    #[test]
    fn sandbox_accepts_codex_values_and_rejects_invalid_or_unsupported_backend() {
        for mode in ["read-only", "workspace-write", "danger-full-access"] {
            assert!(
                route(
                    json!({"executionBackend":"codex-agent", "prompt":"hello", "agentSandbox":mode})
                )
                .is_ok()
            );
        }
        assert!(
            route(
                json!({"executionBackend":"codex-agent", "prompt":"hello", "agentSandbox":"bogus"})
            )
            .is_err()
        );
        for backend in ["cursor-cli-agent", "kiro-acp-agent", "opencode-acp-agent"] {
            for mode in ["read-only", "workspace-write"] {
                assert!(
                    route(
                        json!({"executionBackend":backend, "prompt":"hello", "agentSandbox":mode})
                    )
                    .is_ok()
                );
            }
            assert!(route(json!({"executionBackend":backend, "prompt":"hello", "agentSandbox":"danger-full-access"})).is_err());
        }
    }

    #[test]
    fn output_accepts_schema_and_rejects_invalid_or_unknown_fields() {
        let base = json!({"executionBackend":"codex-agent", "prompt":"hello", "output":{"jsonSchema":{"type":"object"}}});
        assert!(route(base).is_ok());
        for output in [
            json!([]),
            json!({"jsonSchema":{"type":"string"}}),
            json!({"jsonSchema":{"type":"object"}, "extra":true}),
        ] {
            assert!(
                route(json!({"executionBackend":"codex-agent", "prompt":"hello", "output":output}))
                    .is_err()
            );
        }
    }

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
            tool_kind_grants: Default::default(),
            sessions: Default::default(),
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
