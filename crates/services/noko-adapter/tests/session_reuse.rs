//! In-run vendor session reuse (`sessionPolicy`), as Riela does it. Every vendor
//! is a synthetic local executable; nothing here reaches a live agent.
#![cfg(unix)]

use noko_adapter::agent_routes::{
    AgentRouteHost, StepPromptContext, VendorSessions, agent_route_for_step,
};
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
        AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
        VENDOR_SESSION_EVENT_KIND,
    },
    runner::dispatch::MonitoredKind,
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, SessionId};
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

/// One dispatch of one step.
struct Step<'a> {
    session: &'a str,
    step: &'a str,
    backend: &'a str,
    /// `sessionPolicy` of the step.
    policy: Option<Value>,
    /// Another step of the workflow reuses this step's session.
    consumed: bool,
    extra: Value,
}

impl<'a> Step<'a> {
    fn new(session: &'a str, step: &'a str, backend: &'a str) -> Self {
        Self {
            session,
            step,
            backend,
            policy: None,
            consumed: false,
            extra: json!({}),
        }
    }

    fn reusing(mut self, inherit: Option<&str>) -> Self {
        let mut policy = json!({"mode":"reuse"});
        if let Some(step) = inherit {
            policy["inheritFromStepId"] = json!(step);
        }
        self.policy = Some(policy);
        self
    }
}

/// A run's worth of state shared by the dispatches of one test.
struct World {
    dir: tempfile::TempDir,
    sessions: Arc<VendorSessions>,
}

struct Done {
    outcome: Result<NodeOutcome, AdapterError>,
    bound: Vec<String>,
}

impl World {
    fn new() -> Self {
        Self {
            dir: tempfile::tempdir().unwrap(),
            sessions: Arc::default(),
        }
    }

    fn path(&self, name: &str) -> String {
        self.dir.path().join(name).to_string_lossy().into_owned()
    }

    fn script(&self, name: &str, source: &str) -> PathBuf {
        let script = self.dir.path().join(name);
        std::fs::write(
            &script,
            source
                .replace("@LOG@", &self.path("log"))
                .replace("@COUNT@", &self.path("count")),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        script
    }

    fn host(&self, executor: Arc<dyn Executor>, env: &[(&str, String)]) -> AgentRouteHost {
        AgentRouteHost {
            executor,
            env: env
                .iter()
                .map(|(name, value)| ((*name).to_owned(), value.clone()))
                .collect::<BTreeMap<_, _>>(),
            working_dir: self.dir.path().to_path_buf(),
            clock: Arc::new(SystemClock),
            default_deadline: Duration::from_secs(60),
            cleanup_timeout: Duration::from_secs(5),
            teardown_timeout: Duration::from_secs(5),
            resume_vendor_session: None,
            tool_kind_grants: Default::default(),
            sessions: self.sessions.clone(),
        }
    }

    fn route(
        &self,
        step: &Step<'_>,
        executor: Arc<dyn Executor>,
        env: &[(&str, String)],
    ) -> Result<noko_runner::runner::dispatch::MonitoredConfig, AdapterError> {
        let mut payload = json!({
            "id":"node", "executionBackend":step.backend, "prompt":"ASK",
            "sessionStartPromptTemplate":"START",
        });
        if let Some(policy) = &step.policy {
            payload["sessionPolicy"] = policy.clone();
        }
        payload
            .as_object_mut()
            .unwrap()
            .extend(step.extra.as_object().unwrap().clone());
        agent_route_for_step(
            &self.host(executor, env),
            payload.as_object().unwrap(),
            StepPromptContext {
                step_id: step.step.into(),
                session_consumed: step.consumed,
                ..Default::default()
            },
            None,
        )
    }

    async fn dispatch(
        &self,
        step: &Step<'_>,
        executor: Arc<dyn Executor>,
        env: &[(&str, String)],
    ) -> Done {
        let route = self.route(step, executor, env).unwrap();
        let MonitoredKind::Agent { adapter, .. } = route.kind else {
            panic!("expected an agent route");
        };
        let events = Arc::new(Events::default());
        let context = AttemptExecutionContext {
            session_envelope: serde_json::from_value(json!({"sessionId":step.session})).unwrap(),
            step_envelope: serde_json::from_value(
                json!({"executionId":"attempt","stepId":step.step}),
            )
            .unwrap(),
            cancel: CancellationToken::new(),
            teardown_timeout: Duration::from_secs(5),
            events: events.clone(),
        };
        let outcome = adapter.execute_monitored(&route.payload, &context).await;
        let bound = events
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|event| event.kind == VENDOR_SESSION_EVENT_KIND)
            .map(|event| event.backend_session_id.as_ref().unwrap().to_string())
            .collect();
        Done { outcome, bound }
    }

    /// The run loop of `session` ended: what the runner reports to the driver.
    fn end_run(&self, session: &str) {
        let adapter = self.route_adapter();
        adapter.end_session_run(&SessionId::new(session).unwrap());
    }

    fn route_adapter(&self) -> Arc<dyn MonitoredNodeAdapter> {
        let route = self
            .route(
                &Step::new("any", "any", "codex-agent"),
                Arc::new(CodexDriver::new(Arc::new(SystemClock))),
                &[],
            )
            .unwrap();
        let MonitoredKind::Agent { adapter, .. } = route.kind else {
            panic!("expected an agent route");
        };
        adapter
    }

    fn log(&self) -> String {
        std::fs::read_to_string(self.path("log")).unwrap_or_default()
    }
}

/// A one-shot CLI that numbers its conversations `conv-1`, `conv-2`, ... and
/// records its argv and its prompt. A conversation counts as `exit`ed badly
/// when `$FAIL_RUN` names its run.
fn cli_script(record: &str) -> String {
    format!(
        r#"#!/bin/sh
n=$(/bin/cat '@COUNT@' 2>/dev/null || echo 0)
n=$((n+1))
echo $n > '@COUNT@'
printf 'RUN %s\n' "$n" >> '@LOG@'
printf '%s\n' "$@" >> '@LOG@'
/bin/cat > '@LOG@'.stdin$n
/bin/cat <<RECORDS
{record}
RECORDS
if [ "$FAIL_RUN" = "$n" ]; then exit 1; fi
"#
    )
}

fn claude_script() -> String {
    cli_script(r#"{"type":"result","subtype":"success","result":"done","session_id":"conv-$n"}"#)
}

fn antigravity_script() -> String {
    cli_script(
        r#"{"event":"result","result":{"conversation_id":"conv-$n","status":"SUCCESS","response":"done"}}"#,
    )
}

/// A Codex app server that numbers its threads `thread-1`, `thread-2`, ... and
/// logs the requests it gets.
fn codex_script() -> String {
    r##"#!/bin/sh
n=$(/usr/bin/wc -l < '@LOG@' 2>/dev/null || echo 0)
n=$((n/2+1))
IFS= read -r initialize || exit 10
if [ -n "$CODEX_HOME" ]; then
  printf '{"id":0,"result":{"codexHome":"%s"}}\n' "$CODEX_HOME"
else
  printf '%s\n' '{"id":0,"result":{}}'
fi
IFS= read -r initialized || exit 12
IFS= read -r thread || exit 13
printf '%s\n' "$thread" >> '@LOG@'
printf '{"id":1,"result":{"thread":{"id":"thread-%s"}}}\n' "$n"
IFS= read -r turn || exit 15
printf '%s\n' "$turn" >> '@LOG@'
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"item/agentMessage/delta","params":{"delta":"done"}}'
printf '{"method":"turn/completed","params":{"threadId":"thread-%s","turn":{"id":"turn-1","status":"completed"}}}\n' "$n"
while IFS= read -r ignored; do :; done
"##
    .to_owned()
}

/// What each launch of a CLI vendor received: its argv and its prompt (an
/// argument or standard input, whichever the vendor uses).
fn cli_runs(world: &World) -> Vec<(Vec<String>, String)> {
    let log = world.log();
    let mut runs: Vec<Vec<String>> = Vec::new();
    for line in log.lines() {
        if line.starts_with("RUN ") {
            runs.push(Vec::new());
        } else if let Some(run) = runs.last_mut() {
            run.push(line.to_owned());
        }
    }
    runs.into_iter()
        .enumerate()
        .map(|(index, argv)| {
            let stdin = std::fs::read_to_string(world.path(&format!("log.stdin{}", index + 1)))
                .unwrap_or_default();
            let prompt = format!("{} {stdin}", argv.join(" "));
            (argv, prompt)
        })
        .collect()
}

fn resumed(argv: &[String]) -> Option<&str> {
    argv.windows(2)
        .find(|pair| pair[0] == "--resume")
        .map(|pair| pair[1].as_str())
}

/// Codex requests, as (method, resumed thread) per launch, and the turn prompts.
fn codex_runs(world: &World) -> Vec<(String, Option<String>, String)> {
    world
        .log()
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .collect::<Vec<_>>()
        .chunks(2)
        .map(|pair| {
            (
                pair[0]["method"].as_str().unwrap().to_owned(),
                pair[0]["params"]["threadId"].as_str().map(str::to_owned),
                pair[1].to_string(),
            )
        })
        .collect()
}

struct Cli {
    backend: &'static str,
    variable: &'static str,
    script: String,
    executor: fn() -> Arc<dyn Executor>,
}

fn cli_vendors() -> Vec<Cli> {
    vec![
        Cli {
            backend: "claude-code-agent",
            variable: "NOKO_CLAUDE_CODE_AGENT_EXECUTABLE",
            script: claude_script(),
            executor: || Arc::new(ClaudeCodeDriver),
        },
        Cli {
            backend: "antigravity-agent",
            variable: "NOKO_ANTIGRAVITY_AGENT_EXECUTABLE",
            script: antigravity_script(),
            executor: || Arc::new(AntigravityDriver),
        },
    ]
}

impl Cli {
    fn env(&self, world: &World) -> Vec<(&'static str, String)> {
        let path = world.script("vendor", &self.script);
        vec![(self.variable, path.to_string_lossy().into_owned())]
    }
}

#[tokio::test]
async fn a_reusing_step_continues_the_conversation_of_the_step_it_inherits() {
    for vendor in cli_vendors() {
        let world = World::new();
        let env = vendor.env(&world);
        let producer = Step::new("run-1", "producer", vendor.backend);
        let first = world.dispatch(&producer, (vendor.executor)(), &env).await;
        assert_eq!(first.bound, ["conv-1"], "{}", vendor.backend);
        let consumer = Step::new("run-1", "consumer", vendor.backend).reusing(Some("producer"));
        let second = world.dispatch(&consumer, (vendor.executor)(), &env).await;
        assert!(second.outcome.is_ok(), "{}", vendor.backend);
        let runs = cli_runs(&world);
        assert_eq!(resumed(&runs[0].0), None, "{}", vendor.backend);
        assert_eq!(resumed(&runs[1].0), Some("conv-1"), "{}", vendor.backend);
        // The consumer's turn is bound under its own step for later steps.
        assert_eq!(second.bound, ["conv-2"], "{}", vendor.backend);
        assert_eq!(
            world.sessions.get("run-1", "consumer").as_deref(),
            Some("conv-2")
        );
        assert_eq!(
            world.sessions.get("run-1", "producer").as_deref(),
            Some("conv-1")
        );
    }
}

#[tokio::test]
async fn codex_reuse_resumes_the_inherited_thread() {
    let world = World::new();
    let codex = world.script("codex", &codex_script());
    let env = [(
        "NOKO_CODEX_AGENT_EXECUTABLE",
        codex.to_string_lossy().into_owned(),
    )];
    let executor = || -> Arc<dyn Executor> { Arc::new(CodexDriver::new(Arc::new(SystemClock))) };
    let producer = Step::new("run-1", "producer", "codex-agent");
    assert_eq!(
        world.dispatch(&producer, executor(), &env).await.bound,
        ["thread-1"]
    );
    let consumer = Step::new("run-1", "consumer", "codex-agent").reusing(Some("producer"));
    assert!(
        world
            .dispatch(&consumer, executor(), &env)
            .await
            .outcome
            .is_ok()
    );
    let runs = codex_runs(&world);
    assert_eq!(
        (runs[0].0.as_str(), runs[0].1.as_deref()),
        ("thread/start", None)
    );
    assert_eq!(
        (runs[1].0.as_str(), runs[1].1.as_deref()),
        ("thread/resume", Some("thread-1"))
    );
}

#[tokio::test]
async fn a_reusing_step_without_inheritance_continues_its_own_previous_turn() {
    for vendor in cli_vendors() {
        let world = World::new();
        let env = vendor.env(&world);
        let looped = Step::new("run-1", "loop", vendor.backend).reusing(None);
        for _ in 0..3 {
            let done = world.dispatch(&looped, (vendor.executor)(), &env).await;
            assert!(done.outcome.is_ok(), "{}", vendor.backend);
        }
        let runs = cli_runs(&world);
        let resumes: Vec<_> = runs.iter().map(|run| resumed(&run.0)).collect();
        assert_eq!(
            resumes,
            [None, Some("conv-1"), Some("conv-2")],
            "{}",
            vendor.backend
        );
    }
}

#[tokio::test]
async fn a_reusing_step_never_sends_the_session_start_prompt() {
    for vendor in cli_vendors() {
        let world = World::new();
        let env = vendor.env(&world);
        let fresh = Step::new("run-1", "plain", vendor.backend);
        world.dispatch(&fresh, (vendor.executor)(), &env).await;
        let reusing = Step::new("run-1", "again", vendor.backend).reusing(Some("plain"));
        world.dispatch(&reusing, (vendor.executor)(), &env).await;
        // Even the first turn of a reusing step omits it, as Riela does.
        let first = Step::new("run-2", "first", vendor.backend).reusing(None);
        world.dispatch(&first, (vendor.executor)(), &env).await;
        let runs = cli_runs(&world);
        assert!(
            runs[0].1.contains("START"),
            "{}: {}",
            vendor.backend,
            runs[0].1
        );
        assert!(
            !runs[1].1.contains("START") && runs[1].1.contains("ASK"),
            "{}",
            vendor.backend
        );
        assert!(
            !runs[2].1.contains("START") && runs[2].1.contains("ASK"),
            "{}",
            vendor.backend
        );
    }
}

#[tokio::test]
async fn a_new_session_step_never_resumes_even_with_a_conversation_to_resume() {
    let vendor = &cli_vendors()[0];
    let world = World::new();
    let env = vendor.env(&world);
    world
        .dispatch(
            &Step::new("run-1", "producer", vendor.backend),
            (vendor.executor)(),
            &env,
        )
        .await;
    let mut explicit_new = Step::new("run-1", "later", vendor.backend);
    explicit_new.policy = Some(json!({"mode":"new"}));
    world
        .dispatch(&explicit_new, (vendor.executor)(), &env)
        .await;
    world
        .dispatch(
            &Step::new("run-1", "plain", vendor.backend),
            (vendor.executor)(),
            &env,
        )
        .await;
    let runs = cli_runs(&world);
    assert!(runs.iter().all(|run| resumed(&run.0).is_none()));
}

#[tokio::test]
async fn sessions_of_branches_and_callees_are_isolated() {
    let vendor = &cli_vendors()[0];
    let world = World::new();
    let env = vendor.env(&world);
    world
        .dispatch(
            &Step::new("run-1", "producer", vendor.backend),
            (vendor.executor)(),
            &env,
        )
        .await;
    // A fanout branch or a callee runs in a session of its own.
    for session in ["fanout-1", "callee-1"] {
        let consumer = Step::new(session, "consumer", vendor.backend).reusing(Some("producer"));
        world.dispatch(&consumer, (vendor.executor)(), &env).await;
    }
    let runs = cli_runs(&world);
    assert_eq!(resumed(&runs[1].0), None);
    assert_eq!(resumed(&runs[2].0), None);
}

#[tokio::test]
async fn a_resumed_run_starts_a_new_conversation() {
    let vendor = &cli_vendors()[0];
    let world = World::new();
    let env = vendor.env(&world);
    let looped = Step::new("run-1", "loop", vendor.backend).reusing(None);
    world.dispatch(&looped, (vendor.executor)(), &env).await;
    // The run loop ended (a crash and `session resume` end it as well).
    world.end_run("run-1");
    assert!(world.sessions.is_empty());
    world.dispatch(&looped, (vendor.executor)(), &env).await;
    let runs = cli_runs(&world);
    assert_eq!(resumed(&runs[1].0), None);
    // Another session's conversations survive the end of this run.
    world.sessions.set("run-2", "loop", "conv-x".into());
    world.end_run("run-1");
    assert_eq!(
        world.sessions.get("run-2", "loop").as_deref(),
        Some("conv-x")
    );
}

#[tokio::test]
async fn a_failed_turn_binds_nothing_and_a_missing_source_starts_fresh() {
    let vendor = &cli_vendors()[0];
    let world = World::new();
    let mut env = vendor.env(&world);
    env.push(("FAIL_RUN", "1".into()));
    let producer = Step::new("run-1", "producer", vendor.backend);
    let failed = world.dispatch(&producer, (vendor.executor)(), &env).await;
    assert!(failed.outcome.is_err() && failed.bound.is_empty());
    let consumer = Step::new("run-1", "consumer", vendor.backend).reusing(Some("producer"));
    world.dispatch(&consumer, (vendor.executor)(), &env).await;
    let ghost = Step::new("run-1", "ghost", vendor.backend).reusing(Some("never-ran"));
    world.dispatch(&ghost, (vendor.executor)(), &env).await;
    let runs = cli_runs(&world);
    assert_eq!(resumed(&runs[1].0), None);
    assert_eq!(resumed(&runs[2].0), None);
}

#[tokio::test]
async fn a_conversation_is_handed_to_whatever_backend_inherits_it() {
    // Riela keys conversations by step alone and hands the id to the next
    // vendor as is; the vendor then accepts or refuses it.
    let world = World::new();
    let claude = &cli_vendors()[0];
    let env = claude.env(&world);
    world
        .dispatch(
            &Step::new("run-1", "producer", claude.backend),
            (claude.executor)(),
            &env,
        )
        .await;
    let antigravity = &cli_vendors()[1];
    let env = antigravity.env(&world);
    let consumer = Step::new("run-1", "consumer", antigravity.backend).reusing(Some("producer"));
    world
        .dispatch(&consumer, (antigravity.executor)(), &env)
        .await;
    assert_eq!(resumed(&cli_runs(&world)[1].0), Some("conv-1"));
}

#[tokio::test]
async fn backends_that_cannot_resume_refuse_a_reused_conversation_clearly() {
    for (backend, label) in [
        ("opencode-acp-agent", "OpenCode ACP"),
        ("pi-rpc-agent", "Pi RPC"),
    ] {
        let world = World::new();
        world.sessions.set("run-1", "producer", "earlier".into());
        let consumer = Step::new("run-1", "consumer", backend).reusing(Some("producer"));
        let executor: Arc<dyn Executor> = Arc::new(CodexDriver::new(Arc::new(SystemClock)));
        let done = world.dispatch(&consumer, executor, &[]).await;
        let error = done.outcome.unwrap_err().0;
        assert_eq!(error, format!("{label} session resume is unsupported"));
        // Before any such conversation exists the first turn simply runs.
        let first = Step::new("run-9", "consumer", backend).reusing(Some("producer"));
        let executor: Arc<dyn Executor> = Arc::new(CodexDriver::new(Arc::new(SystemClock)));
        let done = world.dispatch(&first, executor, &[]).await;
        assert_ne!(
            done.outcome.err().map(|error| error.0),
            Some(format!("{label} session resume is unsupported"))
        );
    }
}

fn acp_script(load_session: bool) -> String {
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
        result = {}
    elif method == 'session/prompt':
        chunk(message['params']['sessionId'], 'fresh')
        result = {'stopReason': 'end_turn'}
    send({'id': message['id'], 'result': result})
"##
    .replace("@LOAD@", if load_session { "True" } else { "False" })
}

#[tokio::test]
async fn an_acp_agent_without_load_session_names_why_it_cannot_continue() {
    let world = World::new();
    let launcher = world.script("acp", &acp_script(false));
    let executor = || -> Arc<dyn Executor> {
        Arc::new(
            ConfinedAcpExecutor::new(
                AcpBackend::Kiro,
                launcher.clone(),
                world.dir.path().to_path_buf(),
                Arc::new(SystemClock),
            )
            .unwrap(),
        )
    };
    let producer = Step::new("run-1", "producer", "kiro-acp-agent");
    assert_eq!(
        world.dispatch(&producer, executor(), &[]).await.bound,
        ["acp-new"]
    );
    let consumer = Step::new("run-1", "consumer", "kiro-acp-agent").reusing(Some("producer"));
    let error = world
        .dispatch(&consumer, executor(), &[])
        .await
        .outcome
        .unwrap_err()
        .0;
    assert!(error.contains("loadSession"), "{error}");
    assert!(
        error.starts_with("non-retryable ACP -32602 invalid parameters: "),
        "{error}"
    );
}

#[tokio::test]
async fn an_acp_agent_with_load_session_loads_the_inherited_session() {
    let world = World::new();
    let launcher = world.script("acp", &acp_script(true));
    let executor = || -> Arc<dyn Executor> {
        Arc::new(
            ConfinedAcpExecutor::new(
                AcpBackend::Kiro,
                launcher.clone(),
                world.dir.path().to_path_buf(),
                Arc::new(SystemClock),
            )
            .unwrap(),
        )
    };
    let producer = Step::new("run-1", "producer", "kiro-acp-agent");
    world.dispatch(&producer, executor(), &[]).await;
    let consumer = Step::new("run-1", "consumer", "kiro-acp-agent").reusing(Some("producer"));
    assert!(
        world
            .dispatch(&consumer, executor(), &[])
            .await
            .outcome
            .is_ok()
    );
    let methods: Vec<_> = world
        .log()
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap()["method"].to_string())
        .collect();
    assert!(
        methods.contains(&"\"session/load\"".to_owned()),
        "{methods:?}"
    );
}

/// A private authentication home, which a Codex tool policy preset requires.
fn codex_home(world: &World) -> Vec<(&'static str, String)> {
    let home = world.dir.path().join("home");
    let codex = home.join(".codex");
    std::fs::create_dir_all(&codex).unwrap();
    std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::set_permissions(&codex, std::fs::Permissions::from_mode(0o700)).unwrap();
    let auth = codex.join("auth.json");
    std::fs::write(&auth, br#"{"token":"synthetic"}"#).unwrap();
    std::fs::set_permissions(&auth, std::fs::Permissions::from_mode(0o600)).unwrap();
    vec![
        ("HOME", home.to_string_lossy().into_owned()),
        ("CODEX_HOME", codex.to_string_lossy().into_owned()),
    ]
}

#[tokio::test]
async fn a_preset_codex_thread_is_ephemeral_unless_a_step_reuses_it() {
    let executor = || -> Arc<dyn Executor> { Arc::new(CodexDriver::new(Arc::new(SystemClock))) };
    for consumed in [false, true] {
        let world = World::new();
        let codex = world.script("codex", &codex_script());
        let mut env = codex_home(&world);
        env.push((
            "NOKO_CODEX_AGENT_EXECUTABLE",
            codex.to_string_lossy().into_owned(),
        ));
        let mut producer = Step::new("run-1", "producer", "codex-agent");
        producer.extra = json!({"agentToolPolicy":{"preset":"none"}});
        producer.consumed = consumed;
        let done = world.dispatch(&producer, executor(), &env).await;
        assert!(done.outcome.is_ok(), "{:?}", done.outcome);
        let start: Value = serde_json::from_str(world.log().lines().next().unwrap()).unwrap();
        assert_eq!(
            start["params"]["ephemeral"],
            json!(!consumed),
            "consumed={consumed}"
        );
        // An ephemeral thread is not resumable, so it is never bound.
        assert_eq!(done.bound, if consumed { vec!["thread-1"] } else { vec![] });
        assert_eq!(world.sessions.get("run-1", "producer").is_some(), consumed);
        if consumed {
            let mut consumer =
                Step::new("run-1", "consumer", "codex-agent").reusing(Some("producer"));
            consumer.extra = json!({"agentToolPolicy":{"preset":"none"}});
            assert!(
                world
                    .dispatch(&consumer, executor(), &env)
                    .await
                    .outcome
                    .is_ok()
            );
            let runs = codex_runs(&world);
            assert_eq!(runs[1].0, "thread/resume");
            assert_eq!(runs[1].1.as_deref(), Some("thread-1"));
        }
    }
}

#[tokio::test]
async fn a_preset_codex_step_that_reuses_its_own_thread_is_not_ephemeral() {
    let world = World::new();
    let codex = world.script("codex", &codex_script());
    let mut env = codex_home(&world);
    env.push((
        "NOKO_CODEX_AGENT_EXECUTABLE",
        codex.to_string_lossy().into_owned(),
    ));
    let mut looped = Step::new("run-1", "loop", "codex-agent").reusing(None);
    looped.extra = json!({"agentToolPolicy":{"preset":"none"}});
    for _ in 0..2 {
        let executor: Arc<dyn Executor> = Arc::new(CodexDriver::new(Arc::new(SystemClock)));
        assert!(
            world
                .dispatch(&looped, executor, &env)
                .await
                .outcome
                .is_ok()
        );
    }
    let runs = codex_runs(&world);
    assert_eq!(runs[0].0, "thread/start");
    assert_eq!(
        (runs[1].0.as_str(), runs[1].1.as_deref()),
        ("thread/resume", Some("thread-1"))
    );
}
