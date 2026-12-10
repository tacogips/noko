//! The nested `agy` stream-json wire format, driven through a fake executable.
#![cfg(unix)]

use noko_ai_agents::{
    core::{
        AgentError, AgentEvent, AuthCoordinationPolicy, ChildEnvironment, EnvMap,
        PermissionDecision, PermissionMode, PermissionPrompt, RetryPolicy, SessionConfig,
        TurnInput, TurnResult, Vendor,
    },
    driver::antigravity::AntigravityDriver,
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use serde_json::{Value, json};
use std::{
    os::unix::fs::PermissionsExt,
    path::Path,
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

fn config(executable: &Path) -> SessionConfig {
    SessionConfig {
        vendor: Vendor::Antigravity,
        protocol_version: "1.0".into(),
        model: None,
        system_prompt: None,
        working_dir: None,
        executable: Some(executable.to_string_lossy().into_owned()),
        arguments: vec![],
        env: EnvMap::new(),
        extra_env: ChildEnvironment::new(),
        base_url: None,
        provider_name: None,
        api_key_env: None,
        effort: None,
        web_search: false,
        tool_policy_preset: None,
        permissions: PermissionMode::Ask,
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

async fn run(records: &[Value]) -> (TurnResult, Vec<AgentEvent>) {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("agy");
    let lines: String = records.iter().map(|record| format!("{record}\n")).collect();
    std::fs::write(
        &script,
        format!("#!/bin/sh\n/bin/cat <<'RECORDS'\n{lines}RECORDS\n"),
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut session = AntigravityDriver
        .open_session(config(&script), Arc::new(Client))
        .await
        .unwrap();
    let sink = Sink::default();
    let input = TurnInput {
        prompt: "hello".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    let result = session
        .prompt(CancellationToken::new(), input, &sink)
        .await
        .unwrap();
    let events = sink.0.lock().unwrap().clone();
    (result, events)
}

fn delta(text: &str) -> Value {
    json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,
        "state":"ACTIVE","step_type":"agent_response","text_delta":text}})
}

#[tokio::test]
async fn nested_result_snapshot_replaces_deltas_and_keeps_vendor_total() {
    let (result, events) = run(&[
        delta("Hel"),
        delta("lo"),
        json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,
            "step_type":"agent_response","thinking_delta":"reason"}}),
        json!({"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS",
            "response":"Hello!","usage":{"input_tokens":10,"output_tokens":4,"total_tokens":99}}}),
    ])
    .await;
    assert_eq!(result.result_text, "Hello!");
    assert_eq!(result.vendor_session_id.as_deref(), Some("conv-1"));
    let usage = result.usage.unwrap();
    assert_eq!(usage.input_tokens, Some(10));
    assert_eq!(usage.output_tokens, Some(4));
    assert_eq!(usage.total_tokens, Some(99));
    assert!(events.contains(&AgentEvent::TextDelta("Hel".into())));
    assert!(events.contains(&AgentEvent::ThinkingDelta("reason".into())));
    assert!(events.contains(&AgentEvent::ResponseSnapshot("Hello!".into())));
}

#[tokio::test]
async fn deltas_are_the_answer_without_a_result_snapshot() {
    for result_record in [
        None,
        Some(json!({"event":"result","result":{"status":"SUCCESS","response":""}})),
    ] {
        let mut records = vec![delta("Hel"), delta("lo")];
        records.extend(result_record);
        let (result, _) = run(&records).await;
        assert_eq!(result.result_text, "Hello");
        assert_eq!(result.vendor_session_id.as_deref(), Some("conv-1"));
    }
}

#[tokio::test]
async fn empty_thinking_deltas_are_dropped() {
    let thinking = |name: &str| {
        json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,
            "step_type":"agent_response",name:""}})
    };
    let (_, events) = run(&[
        thinking("thinking_delta"),
        thinking("thought_delta"),
        delta("ok"),
    ])
    .await;
    assert!(
        !events
            .iter()
            .any(|event| matches!(event, AgentEvent::ThinkingDelta(_))),
        "{events:?}"
    );
}

#[tokio::test]
async fn a_non_empty_thought_delta_follows_an_empty_thinking_delta() {
    let step = |fields: serde_json::Value| {
        let mut step = json!({"conversation_id":"conv-1","step_index":1,
            "step_type":"agent_response"});
        step.as_object_mut()
            .unwrap()
            .extend(fields.as_object().unwrap().clone());
        json!({"event":"step_update","step_update":step})
    };
    let (_, events) = run(&[
        step(json!({"thinking_delta":"","thought_delta":"second"})),
        step(json!({"thinking_delta":"first","thought_delta":"ignored"})),
        step(json!({"thought_delta":"only"})),
        delta("ok"),
    ])
    .await;
    let thinking: Vec<_> = events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::ThinkingDelta(text) => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(thinking, ["second", "first", "only"]);
}

#[tokio::test]
async fn error_result_response_never_appears() {
    let (result, events) = run(&[
        delta("partial"),
        json!({"event":"result","result":{"conversation_id":"conv-1","status":"ERROR",
            "response":"must not appear"}}),
    ])
    .await;
    assert_eq!(result.result_text, "partial");
    assert!(!format!("{events:?}").contains("must not appear"));
}

#[tokio::test]
async fn nested_tool_steps_map_to_tool_calls() {
    let parameters = json!({"Path":"/repo/Package.swift"});
    let (result, events) = run(&[
        json!({"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,
            "state":"ACTIVE","step_type":"tool","tool_name":"view_file",
            "tool_info":{"name":"view_file","parameters":parameters}}}),
        json!({"event":"step_update","step_update":{"conversation_id":"c1","step_index":2,
            "state":"DONE","step_type":"tool",
            "tool_info":{"name":"view_file","parameters":parameters,"output":"10 lines"}}}),
        json!({"event":"step_update","step_update":{"step_index":3,"tool_call_id":"call-3",
            "state":"ERROR","step_type":"tool","tool_name":"run_command",
            "tool_info":{"parameters":{"CommandLine":"make"}}}}),
    ])
    .await;
    assert_eq!(result.result_text, "");
    let calls: Vec<_> = events
        .iter()
        .filter_map(|event| match event {
            AgentEvent::ToolCall {
                id,
                title,
                kind,
                status,
                output,
                ..
            } => Some((
                id.as_str(),
                title.as_str(),
                kind.as_deref().unwrap(),
                status.as_deref().unwrap(),
                output.clone(),
            )),
            _ => None,
        })
        .collect();
    assert_eq!(
        calls,
        [
            ("step-2", "/repo/Package.swift", "read", "in_progress", None),
            (
                "step-2",
                "/repo/Package.swift",
                "read",
                "completed",
                Some(json!("10 lines"))
            ),
            ("call-3", "make", "execute", "failed", None),
        ]
    );
}
