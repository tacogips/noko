//! A bound vendor conversation reaches each resumable backend, and only a
//! successful turn binds one. Every vendor is a synthetic local executable.
#![cfg(unix)]

use noko_adapter::agent_routes::{AgentRouteHost, StepPromptContext, agent_route_for_step};
use noko_ai_agents::{
    driver::{
        acp_external::{AcpBackend, ConfinedAcpExecutor},
        antigravity::AntigravityDriver,
        claudecode::ClaudeCodeDriver,
        codex::CodexDriver,
    },
    executor::Executor,
};
use noko_clock::SystemClock;
use noko_runner::{
    dispatch::{
        AttemptEventSink, AttemptExecutionContext, ObservedBackendEvent, VENDOR_SESSION_EVENT_KIND,
    },
    runner::dispatch::MonitoredKind,
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome};
use noko_workflow::model::NodeId;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Events(Mutex<Vec<ObservedBackendEvent>>);
impl AttemptEventSink for Events {
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push(event);
            Ok(())
        })
    }
}

struct Fixture {
    dir: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        Self {
            dir: tempfile::tempdir().unwrap(),
        }
    }

    fn script(&self, source: &str) -> PathBuf {
        let script = self.dir.path().join("fake-vendor");
        std::fs::write(&script, source.replace("@LOG@", &self.log_path())).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        script
    }

    fn log_path(&self) -> String {
        self.dir.path().join("log").to_string_lossy().into_owned()
    }

    /// What the fake vendor received.
    fn log(&self) -> String {
        std::fs::read_to_string(self.log_path()).unwrap_or_default()
    }

    async fn dispatch(
        &self,
        backend: &str,
        executor: Arc<dyn Executor>,
        env: &[(&str, &PathBuf)],
        resume: Option<&str>,
    ) -> (Result<NodeOutcome, AdapterError>, Vec<ObservedBackendEvent>) {
        let host = AgentRouteHost {
            executor,
            env: env
                .iter()
                .map(|(name, value)| ((*name).to_owned(), value.to_string_lossy().into_owned()))
                .collect::<BTreeMap<_, _>>(),
            working_dir: self.dir.path().to_path_buf(),
            clock: Arc::new(SystemClock),
            default_deadline: Duration::from_secs(60),
            cleanup_timeout: Duration::from_secs(5),
            teardown_timeout: Duration::from_secs(5),
            resume_vendor_session: resume.map(|id| (NodeId::new("bound").unwrap(), id.to_owned())),
            tool_kind_grants: Default::default(),
            sessions: Default::default(),
        };
        let payload = json!({"id":"bound", "executionBackend":backend, "prompt":"ASK"});
        let route = agent_route_for_step(
            &host,
            payload.as_object().unwrap(),
            StepPromptContext::default(),
            None,
        )
        .unwrap();
        let MonitoredKind::Agent { adapter, .. } = route.kind else {
            panic!("expected an agent route");
        };
        let events = Arc::new(Events::default());
        let context = AttemptExecutionContext {
            session_envelope: serde_json::from_value(json!({"sessionId":"session"})).unwrap(),
            step_envelope: serde_json::from_value(json!({"executionId":"attempt","stepId":"node"}))
                .unwrap(),
            cancel: CancellationToken::new(),
            teardown_timeout: Duration::from_secs(5),
            events: events.clone(),
        };
        let outcome = adapter.execute_monitored(&route.payload, &context).await;
        let events = events.0.lock().unwrap().clone();
        (outcome, events)
    }
}

/// The vendor conversations bound by a turn; the binding must come last.
fn bound(events: &[ObservedBackendEvent]) -> Vec<String> {
    let bindings: Vec<_> = events
        .iter()
        .filter(|event| event.kind == VENDOR_SESSION_EVENT_KIND)
        .map(|event| event.backend_session_id.as_ref().unwrap().to_string())
        .collect();
    if !bindings.is_empty() {
        assert_eq!(events.last().unwrap().kind, VENDOR_SESSION_EVENT_KIND);
    }
    bindings
}

fn codex_script(status: &str) -> String {
    r##"#!/bin/sh
IFS= read -r initialize || exit 10
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 12
IFS= read -r thread || exit 13
printf '%s\n' "$thread" >> '@LOG@'
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 15
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"item/agentMessage/delta","params":{"delta":"done"}}'
printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"@STATUS@"}}}'
while IFS= read -r ignored; do :; done
"##
    .replace("@STATUS@", status)
}

#[tokio::test]
async fn codex_resumes_the_bound_thread_and_binds_after_success_only() {
    for (status, expected) in [("completed", vec!["thread-1"]), ("failed", vec![])] {
        let fixture = Fixture::new();
        let codex = fixture.script(&codex_script(status));
        let (outcome, events) = fixture
            .dispatch(
                "codex-agent",
                Arc::new(CodexDriver::new(Arc::new(SystemClock))),
                &[("NOKO_CODEX_AGENT_EXECUTABLE", &codex)],
                Some("thread-old"),
            )
            .await;
        assert_eq!(outcome.is_ok(), status == "completed", "{outcome:?}");
        let request: Value = serde_json::from_str(fixture.log().lines().next().unwrap()).unwrap();
        assert_eq!(request["method"], "thread/resume");
        assert_eq!(request["params"]["threadId"], "thread-old");
        assert_eq!(bound(&events), expected, "{status}");
    }
}

/// A one-shot CLI that records its argv and prints `records`.
fn cli_script(records: &[Value], exit: u8) -> String {
    let lines: String = records.iter().map(|record| format!("{record}\n")).collect();
    format!(
        "#!/bin/sh\nprintf '%s\\n' \"$@\" > '@LOG@'\n/bin/cat >/dev/null\n/bin/cat <<'RECORDS'\n{lines}RECORDS\nexit {exit}\n"
    )
}

#[tokio::test]
async fn cli_backends_resume_and_bind_after_success_only() {
    let cases: [(&str, Arc<dyn Executor>, &str, Value); 2] = [
        (
            "claude-code-agent",
            Arc::new(ClaudeCodeDriver),
            "NOKO_CLAUDE_CODE_AGENT_EXECUTABLE",
            json!({"type":"result","subtype":"success","result":"done","session_id":"conv-new"}),
        ),
        (
            "antigravity-agent",
            Arc::new(AntigravityDriver),
            "NOKO_ANTIGRAVITY_AGENT_EXECUTABLE",
            json!({"event":"result","result":{"conversation_id":"conv-new","status":"SUCCESS",
                "response":"done"}}),
        ),
    ];
    for (backend, executor, variable, record) in cases {
        for (exit, expected) in [(0, vec!["conv-new"]), (1, vec![])] {
            let fixture = Fixture::new();
            let cli = fixture.script(&cli_script(std::slice::from_ref(&record), exit));
            let (outcome, events) = fixture
                .dispatch(
                    backend,
                    executor.clone(),
                    &[(variable, &cli)],
                    Some("conv-old"),
                )
                .await;
            assert_eq!(outcome.is_ok(), exit == 0, "{backend}: {outcome:?}");
            let argv: Vec<_> = fixture.log().lines().map(str::to_owned).collect();
            assert!(
                argv.windows(2).any(|pair| pair == ["--resume", "conv-old"]),
                "{backend}: {argv:?}"
            );
            assert_eq!(bound(&events), expected, "{backend} exit {exit}");
        }
    }
}

/// A confined ACP agent that replays history while loading a session.
fn acp_script(load_session: bool, stop_reason: &str) -> String {
    r##"#!/usr/bin/python3
import json, sys
def send(message):
    print(json.dumps(dict(message, jsonrpc='2.0')), flush=True)
def chunk(session, text):
    send({'method': 'session/update', 'params': {'sessionId': session, 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': text}}}})
for line in sys.stdin:
    message = json.loads(line)
    method = message.get('method')
    if method is None or 'id' not in message:
        continue
    with open('@LOG@', 'a') as log:
        log.write(line)
    if method == 'initialize':
        result = {'protocolVersion': 1, 'agentCapabilities': {'loadSession': @LOAD@}}
    elif method == 'session/new':
        result = {'sessionId': 'acp-new'}
    elif method == 'session/load':
        chunk(message['params']['sessionId'], 'REPLAYED')
        result = {}
    elif method == 'session/prompt':
        chunk(message['params']['sessionId'], 'fresh')
        result = {'stopReason': '@STOP@'}
    send({'id': message['id'], 'result': result})
"##
    .replace("@LOAD@", if load_session { "True" } else { "False" })
    .replace("@STOP@", stop_reason)
}

async fn dispatch_acp(
    fixture: &Fixture,
    backend: &str,
    kind: AcpBackend,
    script: &str,
    resume: Option<&str>,
) -> (Result<NodeOutcome, AdapterError>, Vec<ObservedBackendEvent>) {
    let launcher = fixture.script(script);
    let executor = ConfinedAcpExecutor::new(
        kind,
        launcher,
        fixture.dir.path().to_path_buf(),
        Arc::new(SystemClock),
    )
    .unwrap();
    fixture
        .dispatch(backend, Arc::new(executor), &[], resume)
        .await
}

fn requests(fixture: &Fixture) -> Vec<Value> {
    fixture
        .log()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

fn methods(requests: &[Value]) -> Vec<&str> {
    requests
        .iter()
        .filter_map(|request| request["method"].as_str())
        .collect()
}

const ACP_BACKENDS: [(&str, AcpBackend); 2] = [
    ("cursor-cli-agent", AcpBackend::Cursor),
    ("kiro-acp-agent", AcpBackend::Kiro),
];

#[tokio::test]
async fn acp_backends_load_the_bound_session_and_drop_replayed_history() {
    for (backend, kind) in ACP_BACKENDS {
        let fixture = Fixture::new();
        let (outcome, events) = dispatch_acp(
            &fixture,
            backend,
            kind,
            &acp_script(true, "end_turn"),
            Some("acp-old"),
        )
        .await;
        assert_eq!(
            outcome.unwrap().output,
            json!({"text":"fresh"}),
            "{backend}"
        );
        assert!(!format!("{events:?}").contains("REPLAYED"), "{backend}");
        assert_eq!(bound(&events), ["acp-old"], "{backend}");
        let requests = requests(&fixture);
        assert_eq!(
            methods(&requests),
            ["initialize", "session/load", "session/prompt"],
            "{backend}"
        );
        assert_eq!(
            requests[1]["params"],
            json!({"sessionId":"acp-old", "cwd":fixture.dir.path(), "mcpServers":[]})
        );
        assert_eq!(requests[2]["params"]["sessionId"], "acp-old");
    }
}

#[tokio::test]
async fn acp_backends_bind_a_new_session_after_success_only() {
    for (backend, kind) in ACP_BACKENDS {
        for (stop_reason, expected) in [("end_turn", vec!["acp-new"]), ("refusal", vec![])] {
            let fixture = Fixture::new();
            let (outcome, events) = dispatch_acp(
                &fixture,
                backend,
                kind,
                &acp_script(true, stop_reason),
                None,
            )
            .await;
            assert_eq!(outcome.is_ok(), stop_reason == "end_turn", "{outcome:?}");
            assert_eq!(bound(&events), expected, "{backend} {stop_reason}");
            assert!(methods(&requests(&fixture)).contains(&"session/new"));
        }
    }
}

#[tokio::test]
async fn acp_resume_without_load_session_fails_without_a_new_session() {
    for (backend, kind) in ACP_BACKENDS {
        let fixture = Fixture::new();
        let (outcome, events) = dispatch_acp(
            &fixture,
            backend,
            kind,
            &acp_script(false, "end_turn"),
            Some("acp-old"),
        )
        .await;
        assert!(outcome.is_err(), "{backend}");
        assert!(bound(&events).is_empty(), "{backend}");
        assert_eq!(methods(&requests(&fixture)), ["initialize"], "{backend}");
    }
}
