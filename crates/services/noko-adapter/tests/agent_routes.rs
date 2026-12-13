use noko_acp::client::ClientHandler;
use noko_adapter::{
    AgentBackend,
    agent_routes::{AgentRouteHost, DenyPermissionClient, agent_backend, agent_route},
};
use noko_ai_agents::executor::ScriptedExecutor;
use noko_clock::SystemClock;
use noko_workflow::instance::Backend;
use serde_json::{Map, Value, json};
use std::{collections::BTreeMap, path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

fn host() -> AgentRouteHost {
    AgentRouteHost {
        executor: Arc::new(ScriptedExecutor::default()),
        env: BTreeMap::new(),
        working_dir: PathBuf::from("/tmp"),
        clock: Arc::new(SystemClock),
        default_deadline: Duration::from_secs(60),
        cleanup_timeout: Duration::from_secs(1),
        teardown_timeout: Duration::from_secs(1),
        resume_vendor_session: None,
        tool_kind_grants: Default::default(),
        sessions: Default::default(),
    }
}
fn payload(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}
fn error(value: Value) -> String {
    match agent_route(&host(), &payload(value)) {
        Ok(_) => panic!("expected rejection"),
        Err(e) => e.0,
    }
}

#[test]
fn backend_mapping_is_exhaustive() {
    for (backend, expected) in [
        (Backend::CodexAgent, AgentBackend::Codex),
        (Backend::ClaudeCodeAgent, AgentBackend::ClaudeCode),
        (Backend::CursorCliAgent, AgentBackend::CursorAcp),
        (Backend::KiroAcpAgent, AgentBackend::KiroAcp),
        (Backend::MuseAcpAgent, AgentBackend::MuseAcp),
        (Backend::OpenCodeAcpAgent, AgentBackend::OpenCodeAcp),
        (Backend::PiRpcAgent, AgentBackend::PiRpc),
        (Backend::AntigravityAgent, AgentBackend::Antigravity),
        (Backend::OpenAi, AgentBackend::OpenAi),
        (Backend::Anthropic, AgentBackend::Anthropic),
        (Backend::Gemini, AgentBackend::Gemini),
        (Backend::Cursor, AgentBackend::CursorSdk),
    ] {
        assert_eq!(agent_backend(&backend), expected);
    }
}
#[test]
fn rejects_template_prompt() {
    for field in [
        "prompt",
        "promptTemplate",
        "systemPrompt",
        "systemPromptTemplate",
    ] {
        let mut p = payload(json!({"executionBackend":"codex-agent", "prompt":"hello"}));
        p.insert(field.into(), json!("hello {{name}}"));
        assert_eq!(
            agent_route(&host(), &p).err().unwrap().0,
            "agent prompt templates require rendering"
        );
    }
}
#[test]
fn rejects_unknown_key() {
    assert_eq!(
        error(json!({"unexpected":true})),
        "unsupported agent payload field unexpected"
    );
}
#[test]
fn rejects_missing_backend() {
    assert!(error(json!({"prompt":"hello"})).contains("executionBackend"));
}
#[test]
fn requires_environment() {
    let p = payload(
        json!({"executionBackend":"codex-agent", "prompt":"hello", "requiredEnvironment":["TOKEN"]}),
    );
    assert!(agent_route(&host(), &p).is_err());
    let mut h = host();
    h.env.insert("TOKEN".into(), "synthetic".into());
    assert!(agent_route(&h, &p).is_ok());
}
#[tokio::test]
async fn deny_client_cancels_permission() {
    let client = DenyPermissionClient;
    assert_eq!(
        client
            .handle_request(
                CancellationToken::new(),
                "session/request_permission",
                json!({})
            )
            .await
            .unwrap(),
        json!({"outcome":{"outcome":"cancelled"}})
    );
    assert_eq!(
        client
            .handle_request(CancellationToken::new(), "unknown", json!({}))
            .await
            .unwrap_err()
            .code,
        -32601
    );
}
#[test]
fn literal_prompt_builds_route() {
    let route = agent_route(
        &host(),
        &payload(json!({"executionBackend":"codex-agent", "prompt":"hello"})),
    )
    .unwrap();
    assert_eq!(route.payload.input, json!({"prompt":"hello"}));
}

#[test]
fn rejects_cursor_sdk_and_accepts_acp() {
    assert!(
        agent_route(
            &host(),
            &payload(json!({"executionBackend":"official/cursor-sdk", "prompt":"hello"}))
        )
        .is_err()
    );
    assert!(
        agent_route(
            &host(),
            &payload(json!({"executionBackend":"cursor-cli-agent", "prompt":"hello"}))
        )
        .is_ok()
    );
}

#[test]
fn kiro_and_cursor_routes_accept_new_and_resumed_sessions() {
    for backend in [
        "kiro-acp-agent",
        "cursor-cli-agent",
        "muse-acp-agent",
        "museAcpAgent",
    ] {
        let p = payload(json!({"id":"bound", "executionBackend":backend, "prompt":"hello"}));
        let mut h = host();
        assert!(agent_route(&h, &p).is_ok(), "{backend}");
        h.resume_vendor_session = Some((
            noko_workflow::model::NodeId::new("bound").unwrap(),
            "session".into(),
        ));
        assert!(agent_route(&h, &p).is_ok(), "{backend}");
    }
}

#[test]
fn opencode_route_accepts_new_session_and_rejects_resume() {
    for name in ["opencode-acp-agent", "opencodeAcpAgent"] {
        let p = payload(json!({"id":"bound", "executionBackend":name, "prompt":"hello"}));
        let mut h = host();
        assert!(agent_route(&h, &p).is_ok());
        h.resume_vendor_session = Some((
            noko_workflow::model::NodeId::new("bound").unwrap(),
            "session".into(),
        ));
        assert_eq!(
            agent_route(&h, &p).err().unwrap().0,
            "OpenCode ACP session resume is unsupported"
        );
    }
}

#[test]
fn muse_rejects_effort() {
    assert!(
        agent_route(
            &host(),
            &payload(
                json!({"executionBackend":"muse-acp-agent", "prompt":"hello", "effort":"high"})
            )
        )
        .is_err()
    );
}
