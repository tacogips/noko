use std::{sync::Arc, time::Duration};

use noko_acp::client::ClientHandler;
use noko_ai_agents::{
    agent::AgentConfig,
    core::{
        AgentError, AuthCoordinationPolicy, ChildEnvironment, CodexError, EnvMap, HomeKeptReason,
        PermissionMode, RetryPolicy, SessionConfig, TurnResult, Vendor,
    },
    executor::{ScriptedExecutor, ScriptedSession},
    inproc::{Host, HostOptions},
};
use noko_clock::SystemClock;
use serde_json::json;
use tokio_util::sync::CancellationToken;

struct Handler;
impl ClientHandler for Handler {}

fn config() -> SessionConfig {
    SessionConfig {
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

fn host() -> Host {
    Host::new(
        Arc::new(ScriptedExecutor::default()),
        Arc::new(Handler),
        HostOptions {
            env: EnvMap::new(),
            agent_config: AgentConfig {
                default_vendor: Vendor::Codex,
                default_config: config(),
                permission_cancel_grace: Duration::from_millis(250),
                allowed_tool_kinds: Default::default(),
            },
            pipe_capacity: 32,
            clock: Arc::new(SystemClock),
            decorator: None,
        },
    )
}

mod basics;
mod callbacks;
mod concurrency;
mod lifecycle;
mod permissions;
mod shutdown;
mod streams;
mod v2_errors;
