//! `antigravity-agent` routes executed by the real driver against a fake `agy`.
#![cfg(unix)]

use noko_adapter::agent_routes::{
    AgentRouteHost, StepPromptContext, agent_route, agent_route_for_step,
};
use noko_ai_agents::driver::antigravity::AntigravityDriver;
use noko_clock::SystemClock;
use noko_runner::{
    dispatch::{
        AttemptEventSink, AttemptExecutionContext, ObservedBackendEvent, agent::STEP_INPUT_KEY,
    },
    runner::dispatch::MonitoredKind,
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome};
use noko_workflow::model::NodeId;
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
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

    /// A fake `agy` that records its NUL-separated argv and prints `records`.
    fn agy(&self, name: &str, records: &[Value], exit: u8) -> PathBuf {
        let script = self.dir.path().join(name);
        let args = self.args_path(name);
        let lines: String = records.iter().map(|record| format!("{record}\n")).collect();
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\nprintf '%s\\0' \"$@\" > '{}'\n/bin/cat <<'RECORDS'\n{lines}RECORDS\nexit {exit}\n",
                args.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        script
    }

    fn args_path(&self, name: &str) -> PathBuf {
        self.dir.path().join(format!("{name}.args"))
    }

    fn args(&self, name: &str) -> Vec<String> {
        let recorded = std::fs::read_to_string(self.args_path(name)).unwrap();
        recorded
            .strip_suffix('\0')
            .unwrap()
            .split('\0')
            .map(str::to_owned)
            .collect()
    }

    fn host(&self, env: &[(&str, &Path)]) -> AgentRouteHost {
        AgentRouteHost {
            executor: Arc::new(AntigravityDriver),
            env: env
                .iter()
                .map(|(name, value)| ((*name).to_owned(), value.to_string_lossy().into_owned()))
                .collect::<BTreeMap<_, _>>(),
            working_dir: self.dir.path().to_path_buf(),
            clock: Arc::new(SystemClock),
            default_deadline: Duration::from_secs(60),
            cleanup_timeout: Duration::from_secs(5),
            teardown_timeout: Duration::from_secs(5),
            resume_vendor_session: None,
            tool_kind_grants: Default::default(),
            sessions: Default::default(),
        }
    }
}

fn payload(extra: Value) -> Map<String, Value> {
    let mut payload = json!({"id":"bound", "executionBackend":"antigravity-agent", "prompt":"ASK"})
        .as_object()
        .unwrap()
        .clone();
    payload.extend(extra.as_object().unwrap().clone());
    payload
}

async fn dispatch(
    host: &AgentRouteHost,
    payload: &Map<String, Value>,
    step_input: Option<Value>,
) -> (Result<NodeOutcome, AdapterError>, Vec<ObservedBackendEvent>) {
    let mut route =
        agent_route_for_step(host, payload, StepPromptContext::default(), None).unwrap();
    if let Some(input) = step_input {
        route.payload.input[STEP_INPUT_KEY] = input;
    }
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

fn success() -> Vec<Value> {
    vec![
        json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,
            "state":"ACTIVE","step_type":"agent_response","text_delta":"Hel"}}),
        json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":2,
            "state":"DONE","step_type":"tool","tool_name":"read_file",
            "tool_info":{"name":"read_file","parameters":{"Path":"/repo/a"},"output":"1 line"}}}),
        json!({"event":"result","result":{"conversation_id":"conv-1","status":"SUCCESS",
            "response":"Hello","usage":{"input_tokens":10,"output_tokens":4,"total_tokens":99}}}),
    ]
}

#[tokio::test]
async fn success_reports_text_argv_order_usage_and_tool_events() {
    let fixture = Fixture::new();
    fixture.agy("agy", &success(), 0);
    // The default `agy` is found on the host PATH.
    let host = fixture.host(&[("PATH", fixture.dir.path())]);
    let payload = payload(json!({
        "model":"gemini-4-neon",
        "effort":"high",
        "agentSandbox":"workspace-write",
        "systemPrompt":"SYSTEM-RULES"
    }));
    let (outcome, events) = dispatch(&host, &payload, None).await;
    assert_eq!(outcome.unwrap().output, json!({"text":"Hello"}));
    assert_eq!(
        fixture.args("agy"),
        [
            "--output-format",
            "stream-json",
            "--model",
            "gemini-4-neon",
            "--disable-slash-commands",
            "--effort",
            "high",
            "--mode",
            "accept-edits",
            "--dangerously-skip-permissions",
            "-p=SYSTEM-RULES\n\nASK",
        ]
    );
    let usage: Vec<_> = events
        .iter()
        .filter(|event| event.kind == "usage")
        .map(|event| event.payload.clone())
        .collect();
    assert_eq!(
        usage,
        [json!({"input_tokens":10,"output_tokens":4,"total_tokens":99})]
    );
    let observed = format!(
        "{:?}",
        events.iter().map(|e| &e.payload).collect::<Vec<_>>()
    );
    assert!(observed.contains("tool_call"), "{observed}");
    assert!(observed.contains("/repo/a"), "{observed}");
    assert!(observed.contains("1 line"), "{observed}");
}

#[tokio::test]
async fn bound_resume_session_reaches_the_command_line() {
    let fixture = Fixture::new();
    let agy = fixture.agy("agy", &success(), 0);
    let mut host = fixture.host(&[("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE", &agy)]);
    host.resume_vendor_session = Some((NodeId::new("bound").unwrap(), "conv-9".into()));
    let (outcome, _) = dispatch(&host, &payload(json!({})), None).await;
    outcome.unwrap();
    assert_eq!(
        fixture.args("agy"),
        [
            "--output-format",
            "stream-json",
            "--resume",
            "conv-9",
            "--disable-slash-commands",
            "--dangerously-skip-permissions",
            "-p=ASK",
        ]
    );
    let (outcome, _) = dispatch(&host, &payload(json!({"id":"other"})), None).await;
    outcome.unwrap();
    assert!(!fixture.args("agy").contains(&"--resume".to_owned()));
}

#[tokio::test]
async fn policy_and_variable_arguments_pass_through_in_order() {
    let fixture = Fixture::new();
    let agy = fixture.agy("agy", &success(), 0);
    let host = fixture.host(&[("RIELA_ANTIGRAVITY_AGENT_EXECUTABLE", &agy)]);
    let payload = payload(json!({
        "agentSandbox":"read-only",
        "agentToolPolicy":{"mode":"backend-arguments", "additionalArguments":["--shared"],
            "antigravityArguments":["--own", "value"]},
        "variables":{"antigravityAdditionalArgs":["--variable"]}
    }));
    let (outcome, _) = dispatch(&host, &payload, None).await;
    outcome.unwrap();
    assert_eq!(
        fixture.args("agy")[2..],
        [
            "--disable-slash-commands",
            "--sandbox",
            "--dangerously-skip-permissions",
            "--shared",
            "--own",
            "value",
            "--variable",
            "-p=ASK",
        ]
    );
}

#[tokio::test]
async fn authored_executable_beats_the_environment_and_ignores_step_input() {
    let fixture = Fixture::new();
    let authored = fixture.agy("authored", &success(), 0);
    let ambient = fixture.agy("ambient", &success(), 0);
    let host = fixture.host(&[("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE", &ambient)]);
    let overridden = payload(json!({"variables":{"antigravityExecutable":authored}}));
    let (outcome, _) = dispatch(&host, &overridden, None).await;
    outcome.unwrap();
    assert!(fixture.args_path("authored").exists());
    assert!(!fixture.args_path("ambient").exists());

    // An empty override is unset, and step input cannot select an executable.
    let unset = payload(json!({"variables":{"antigravityExecutable":""}}));
    let input = json!({"requestVariables":{"antigravityExecutable":"/nonexistent/agy",
        "antigravityAdditionalArgs":["--injected"]}});
    let (outcome, _) = dispatch(&host, &unset, Some(input)).await;
    outcome.unwrap();
    assert!(!fixture.args("ambient").contains(&"--injected".to_owned()));
}

#[tokio::test]
async fn error_result_fails_the_step_or_withholds_its_response() {
    let records = [
        json!({"event":"result","result":{"conversation_id":"conv-1","status":"ERROR",
        "response":"MUST-NOT-APPEAR"}}),
    ];
    let fixture = Fixture::new();
    for (name, exit) in [("failing", 1), ("quiet", 0)] {
        let agy = fixture.agy(name, &records, exit);
        let host = fixture.host(&[("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE", &agy)]);
        let (outcome, events) = dispatch(&host, &payload(json!({})), None).await;
        // The process exit status alone decides success.
        assert_eq!(outcome.is_ok(), exit == 0, "{name}: {outcome:?}");
        if let Ok(outcome) = &outcome {
            assert_eq!(outcome.output, json!({"text":""}));
        }
        assert!(!format!("{outcome:?}{events:?}").contains("MUST-NOT-APPEAR"));
    }
}

// Riela parity: only the exit status fails a turn, so a failed result that
// exits 0 keeps the text already streamed and withholds its own response.
#[tokio::test]
async fn error_result_with_exit_zero_keeps_the_streamed_deltas() {
    let delta = |text: &str| {
        json!({"event":"step_update","step_update":{"conversation_id":"conv-1","step_index":1,
            "state":"ACTIVE","step_type":"agent_response","text_delta":text}})
    };
    let fixture = Fixture::new();
    let agy = fixture.agy(
        "agy",
        &[
            delta("Par"),
            delta("tial"),
            json!({"event":"result","result":{"conversation_id":"conv-1","status":"ERROR",
                "response":"MUST-NOT-APPEAR"}}),
        ],
        0,
    );
    let host = fixture.host(&[("NOKO_ANTIGRAVITY_AGENT_EXECUTABLE", &agy)]);
    let (outcome, events) = dispatch(&host, &payload(json!({})), None).await;
    assert_eq!(outcome.unwrap().output, json!({"text":"Partial"}));
    assert!(!format!("{events:?}").contains("MUST-NOT-APPEAR"));
}

#[tokio::test]
async fn missing_executable_fails_at_dispatch_with_its_name() {
    let fixture = Fixture::new();
    let host = fixture.host(&[("PATH", fixture.dir.path())]);
    // Route construction does not require the executable.
    let (outcome, _) = dispatch(&host, &payload(json!({})), None).await;
    assert_eq!(
        outcome.unwrap_err().0,
        "antigravity-agent executable is not available: agy"
    );
    let named = payload(json!({"variables":{"antigravityExecutable":"/nonexistent/agy"}}));
    let (outcome, _) = dispatch(&host, &named, None).await;
    assert_eq!(
        outcome.unwrap_err().0,
        "antigravity-agent executable is not available: /nonexistent/agy"
    );
    let relative = payload(json!({"variables":{"antigravityExecutable":"./missing-agy"}}));
    let (outcome, _) = dispatch(&host, &relative, None).await;
    assert_eq!(
        outcome.unwrap_err().0,
        "antigravity-agent executable is not available: ./missing-agy"
    );
}

#[tokio::test]
async fn relative_executable_resolves_against_the_working_directory() {
    let fixture = Fixture::new();
    fixture.agy("relative", &success(), 0);
    let host = fixture.host(&[]);
    let relative = payload(json!({"variables":{"antigravityExecutable":"./relative"}}));
    let (outcome, _) = dispatch(&host, &relative, None).await;
    assert_eq!(outcome.unwrap().output, json!({"text":"Hello"}));
}

#[test]
fn presets_and_foreign_arguments_are_refused() {
    let fixture = Fixture::new();
    let host = fixture.host(&[]);
    let error = |payload: Map<String, Value>| agent_route(&host, &payload).err().unwrap().0;
    for preset in ["none", "web-search", "shell-readonly"] {
        let message = error(payload(json!({"agentToolPolicy":{"preset":preset}})));
        assert!(
            message.contains("antigravity-agent")
                && message.contains("preset restriction")
                && message.contains(preset),
            "{message}"
        );
    }
    for field in ["codexArguments", "claudeArguments", "cursorArguments"] {
        assert_eq!(
            error(payload(json!({"agentToolPolicy":{field:["--a"]}}))),
            "unsupported agentToolPolicy arguments"
        );
    }
    for backend in ["codex-agent", "claude-code-agent", "cursor-cli-agent"] {
        assert_eq!(
            error(payload(json!({"executionBackend":backend,
                "agentToolPolicy":{"antigravityArguments":["--a"]}}))),
            "unsupported agentToolPolicy arguments"
        );
    }
}
