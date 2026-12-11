#![cfg(unix)]
use noko_ai_agents::{
    core::*,
    driver::acp_external::{AcpBackend, ConfinedAcpExecutor},
    executor::{BoxFuture, ClientHandle, EventSink, Executor},
};
use std::{
    os::unix::fs::PermissionsExt,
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
fn config(vendor: Vendor) -> SessionConfig {
    SessionConfig {
        vendor,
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
#[tokio::test]
async fn subprocess_streams_text_and_rejects_permissions_for_cursor() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys, os
assert sys.argv[1:] == ['acp']
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize':
        result = {'protocolVersion': 1, 'agentCapabilities': {}}
    elif method == 'session/new':
        assert msg['params']['mcpServers'] == []
        result = {'sessionId': 'test'}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','id':88,'method':'session/request_permission','params':{'sessionId':'test','toolCall':{'kind':'execute','title':'secret command','rawInput':{'secret':'do-not-record'}},'options':[]}}), flush=True)
        permission = json.loads(sys.stdin.readline())
        assert permission['result']['outcome']['outcome'] == 'cancelled'
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'hello'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else:
        continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
    if method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'late'}}}}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    for (backend, vendor) in [(AcpBackend::Cursor, Vendor::CursorAcp)] {
        let executor = ConfinedAcpExecutor::new(
            backend,
            launcher.clone(),
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut session_config = config(vendor);
        session_config.model = Some("auto".into());
        session_config.permissions = PermissionMode::Ask;
        let mut session = executor
            .open_session(session_config, Arc::new(Client))
            .await
            .unwrap();
        let sink = Sink::default();
        let changed_model = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "hi".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: Some("different".into()),
                    effort_override: None,
                },
                &sink,
            )
            .await;
        assert!(matches!(changed_model, Err(AgentError::InvalidParams(_))));
        let result = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "hi".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: Some("auto".into()),
                    effort_override: None,
                },
                &sink,
            )
            .await
            .unwrap();
        assert_eq!(result.result_text, "hello");
        assert_eq!(
            *sink.0.lock().unwrap(),
            vec![
                AgentEvent::PermissionDenied {
                    tool_name: "execute".into(),
                    request_id: serde_json::json!(88)
                },
                AgentEvent::TextDelta("hello".into())
            ]
        );
        let second = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "second".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &sink,
            )
            .await;
        assert!(matches!(second, Err(AgentError::InvalidParams(_))));
        session.close().await.unwrap();
    }
}

struct CancellingSink(CancellationToken);
impl EventSink for CancellingSink {
    fn emit(&self, _: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        self.0.cancel();
        Box::pin(async { Ok(()) })
    }
}
#[tokio::test]
async fn cancellation_during_prompt_closes_the_session() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test'}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'started'}}}}), flush=True)
        continue
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    for (backend, vendor) in [
        (AcpBackend::Cursor, Vendor::CursorAcp),
        (AcpBackend::OpenCode, Vendor::OpenCodeAcp),
    ] {
        let executor = ConfinedAcpExecutor::new(
            backend,
            launcher.clone(),
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut session = executor
            .open_session(config(vendor), Arc::new(Client))
            .await
            .unwrap();
        let cancel = CancellationToken::new();
        let input = TurnInput {
            prompt: "wait".into(),
            images: vec![],
            output_schema: None,
            model_override: None,
            effort_override: None,
        };
        let result = session
            .prompt(cancel.clone(), input.clone(), &CancellingSink(cancel))
            .await;
        assert!(matches!(result, Err(AgentError::Cancelled)));
        assert!(matches!(
            session
                .prompt(CancellationToken::new(), input, &Sink::default())
                .await,
            Err(AgentError::InvalidParams(_))
        ));
        session.close().await.unwrap();
    }
}
#[tokio::test]
async fn unsolicited_prompt_response_fails_closed() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(
        &launcher,
        r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get('method') == 'initialize':
        print(json.dumps({'jsonrpc':'2.0','id':2,'result':{'stopReason':'end_turn'}}), flush=True)
        result = {'protocolVersion': 1}
    elif msg.get('method') == 'session/new': result = {'sessionId':'test'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##,
    )
    .unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    assert!(
        executor
            .open_session(config(Vendor::CursorAcp), Arc::new(Client))
            .await
            .is_err()
    );
}

// This fixture runs only local synthetic processes in the launcher's process group.
struct CustodyFixture {
    dir: tempfile::TempDir,
    parent: rustix::process::Pid,
    armed: bool,
}
impl Drop for CustodyFixture {
    fn drop(&mut self) {
        // Also clean up if an assertion fails before the session is dropped.
        if self.armed {
            let _ = rustix::process::kill_process_group(self.parent, rustix::process::Signal::KILL);
        }
    }
}

// Each synthetic process holds its own lock for its entire lifetime. The OS
// releases it on exit even if the process remains as a zombie.
fn process_running(lock_path: &std::path::Path) -> bool {
    let file = std::fs::File::open(lock_path).unwrap();
    match rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => false, // Dropping the file releases the probe lock.
        Err(rustix::io::Errno::AGAIN) => true,
        Err(error) => panic!("failed to probe {}: {error}", lock_path.display()),
    }
}

async fn custody_session() -> (CustodyFixture, Box<dyn noko_ai_agents::executor::Session>) {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(
        &launcher,
        r##"#!/usr/bin/python3
import fcntl, json, os, signal, subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', '''
import fcntl, signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
lock = open('descendant.lock', 'w')
fcntl.flock(lock, fcntl.LOCK_EX)
open('descendant-ready', 'w').close()
time.sleep(300)
'''])
lock = open('parent.lock', 'w')
fcntl.flock(lock, fcntl.LOCK_EX)
deadline = time.monotonic() + 5
while not os.path.exists('descendant-ready'):
    if time.monotonic() >= deadline: raise RuntimeError('descendant did not start')
    time.sleep(0.01)
with open('pids', 'w') as f: f.write(str(os.getpid()) + ' ' + str(child.pid))
def term(sig, frame):
    with open('term', 'w') as f: f.write('received')
signal.signal(signal.SIGTERM, term)
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get('method') == 'initialize': result = {'protocolVersion': 1}
    elif msg.get('method') == 'session/new': result = {'sessionId': 'test'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
while True: time.sleep(1)
"##,
    )
    .unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let session = executor
        .open_session(config(Vendor::CursorAcp), Arc::new(Client))
        .await
        .unwrap();
    let pids = std::fs::read_to_string(dir.path().join("pids")).unwrap();
    let mut pids = pids
        .split_whitespace()
        .map(|pid| pid.parse::<i32>().unwrap());
    let parent = rustix::process::Pid::from_raw(pids.next().unwrap()).unwrap();
    let _descendant = pids.next().unwrap();
    let fixture = CustodyFixture {
        dir,
        parent,
        armed: true,
    };
    assert!(process_running(&fixture.dir.path().join("parent.lock")));
    assert!(process_running(&fixture.dir.path().join("descendant.lock")));
    (fixture, session)
}

async fn assert_stopped(fixture: &mut CustodyFixture) {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while process_running(&fixture.dir.path().join("parent.lock"))
            || process_running(&fixture.dir.path().join("descendant.lock"))
        {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("managed process and descendant must stop");
    fixture.armed = false;
}
#[tokio::test]
async fn dropping_session_stops_managed_process_and_descendant() {
    let (mut fixture, session) = custody_session().await;
    drop(session);
    assert_stopped(&mut fixture).await;
}
#[tokio::test]
async fn dropping_session_after_cancelled_close_stops_descendant() {
    let (mut fixture, mut session) = custody_session().await;
    {
        let close = session.close();
        tokio::pin!(close);
        tokio::time::timeout(std::time::Duration::from_secs(6), async {
            loop {
                tokio::select! {
                    result = &mut close => panic!("close unexpectedly finished: {result:?}"),
                    () = tokio::time::sleep(std::time::Duration::from_millis(10)) => {
                        if fixture.dir.path().join("term").exists() { break; }
                    }
                }
            }
        })
        .await
        .expect("close must begin group termination");
    }
    drop(session);
    assert_stopped(&mut fixture).await;
}

#[tokio::test]
async fn stop_reason_is_required_and_validated() {
    for (reply, expected) in [
        (r#"{"stopReason":"end_turn"}"#, Some("end_turn")),
        (r#"{"stopReason":"max_tokens"}"#, Some("max_tokens")),
        (
            r#"{"stopReason":"max_turn_requests"}"#,
            Some("max_turn_requests"),
        ),
        (r#"{"stopReason":"refusal"}"#, Some("refusal")),
        (r#"{"stopReason":"cancelled"}"#, Some("cancelled")),
        (r#"{}"#, None),
        (r#"{"stopReason":42}"#, None),
        (r#"{"stopReason":"unknown"}"#, None),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("fake-agent");
        let script = format!(
            r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test'}}
    elif method == 'session/prompt': result = json.loads({reply:?})
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':msg['id'],'result':result}}), flush=True)
"##
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Cursor,
            launcher,
            dir.path().into(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut session = executor
            .open_session(config(Vendor::CursorAcp), Arc::new(Client))
            .await
            .unwrap();
        let result = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "hi".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &Sink::default(),
            )
            .await;
        match expected {
            Some(reason) => assert_eq!(result.unwrap().stop_reason, reason),
            None => assert!(matches!(result, Err(AgentError::Process(_)))),
        }
        session.close().await.unwrap();
    }
}

#[tokio::test]
async fn unsupported_session_options_are_rejected_before_launch() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("must-not-launch");
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut cases = Vec::new();
    let mut c = config(Vendor::CursorAcp);
    c.working_dir = Some(dir.path().join("other"));
    cases.push(c);
    let mut c = config(Vendor::CursorAcp);
    c.executable = Some("ignored".into());
    cases.push(c);
    let mut c = config(Vendor::CursorAcp);
    c.tool_policy_preset = Some(ToolPolicyPreset::NoTools);
    cases.push(c);
    let mut c = config(Vendor::CursorAcp);
    c.cursor_api = Some(CursorApiOptions::default());
    cases.push(c);
    let mut c = config(Vendor::CursorAcp);
    c.retry.max_attempts = 2;
    cases.push(c);
    for c in cases {
        assert!(matches!(
            executor.open_session(c, Arc::new(Client)).await,
            Err(AgentError::InvalidParams(_))
        ));
    }
}

#[path = "acp_external/acp_wire_regressions.rs"]
mod acp_wire_regressions;

#[tokio::test]
async fn model_selection_is_sent_and_setup_rejects_invalid_responses() {
    for (model, reply, advertised, selected, succeeds) in [
        ("allowed-model", "object", true, true, true),
        ("cursor", "object", true, false, true),
        ("allowed-model", "object", false, false, true),
        ("  ", "object", true, false, false),
        ("allowed-model", "array", true, true, false),
        ("allowed-model", "error", true, true, false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("fake-agent");
        let advertised_python = if advertised { "True" } else { "False" };
        let script = format!(
            r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new':
        result = {{'sessionId': 'test'}}
        if {advertised_python}: result['models'] = {{'currentModelId':'default','availableModels':[]}}
    elif method == 'session/set_model':
        assert msg['params']['sessionId'] == 'test'
        open('selected-model', 'w').write(msg['params']['modelId'])
        if {reply:?} == 'error':
            print(json.dumps({{'jsonrpc':'2.0','id':msg['id'],'error':{{'code':-32603,'message':'failure'}}}}), flush=True)
            continue
        result = [] if {reply:?} == 'array' else {{}}
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':msg['id'],'result':result}}), flush=True)
"##
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let executor = ConfinedAcpExecutor::new(
            AcpBackend::Cursor,
            launcher,
            dir.path().into(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let mut session_config = config(Vendor::CursorAcp);
        session_config.model = Some(model.into());
        let result = executor
            .open_session(session_config, Arc::new(Client))
            .await;
        if succeeds {
            let mut session = result.unwrap();
            if selected {
                assert_eq!(
                    std::fs::read_to_string(dir.path().join("selected-model")).unwrap(),
                    model
                );
            } else {
                assert!(!dir.path().join("selected-model").exists());
            }
            session.close().await.unwrap();
        } else {
            assert!(result.is_err());
            if model.trim().is_empty() {
                assert!(!dir.path().join("selected-model").exists());
            } else {
                assert_eq!(
                    std::fs::read_to_string(dir.path().join("selected-model")).unwrap(),
                    model
                );
            }
        }
    }
}

#[tokio::test]
async fn kiro_acp_argv_and_default_model() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys, os
assert sys.argv[1:] == ['acp', '--agent', 'reviewer']
assert not os.environ.get('AWS_SECRET_ACCESS_KEY')
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1, 'agentCapabilities': {'modelSelection': True, 'sessionCapabilities': {'setModel': True}}}
    elif method == 'session/new': result = {'sessionId': 'test'}
    elif method == 'session/set_model': raise AssertionError('unadvertised model selection')
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Kiro,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    for model in ["kiro", "real-model"] {
        let mut c = config(Vendor::KiroAcp);
        c.model = Some(model.into());
        c.arguments = vec!["--agent".into(), "reviewer".into()];
        let mut session = executor.open_session(c, Arc::new(Client)).await.unwrap();
        session.close().await.unwrap();
    }
    let mut c = config(Vendor::KiroAcp);
    c.arguments = vec!["--agent".into(), "--help".into()];
    assert!(matches!(
        executor.open_session(c, Arc::new(Client)).await,
        Err(AgentError::InvalidParams(_))
    ));
}

#[tokio::test]
async fn kiro_acp_selects_only_advertised_real_model() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
assert sys.argv[1:] == ['acp']
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test', 'models': {'currentModelId': 'default', 'availableModels': []}}
    elif method == 'session/set_model':
        assert msg['params'] == {'sessionId': 'test', 'modelId': 'real-model'}
        open('selected-model', 'w').write(msg['params']['modelId'])
        result = {}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Kiro,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    for model in ["kiro", "real-model"] {
        let mut c = config(Vendor::KiroAcp);
        c.model = Some(model.into());
        let mut session = executor.open_session(c, Arc::new(Client)).await.unwrap();
        if model == "kiro" {
            assert!(!dir.path().join("selected-model").exists());
        } else {
            assert_eq!(
                std::fs::read_to_string(dir.path().join("selected-model")).unwrap(),
                model
            );
        }
        session.close().await.unwrap();
    }
}

#[path = "acp_external/opencode_acp.rs"]
mod opencode_acp;

#[path = "acp_external/questions.rs"]
mod questions;

#[tokio::test]
async fn budget_requires_usage_and_rejects_exhaustion() {
    for (index, (reported, succeeds)) in [
        (r#"{"stopReason":"end_turn"}"#, false),
        (
            r#"{"stopReason":"max_tokens","usage":{"inputTokens":1,"outputTokens":1}}"#,
            false,
        ),
        (
            r#"{"stopReason":"end_turn","usage":{"inputTokens":6,"outputTokens":4}}"#,
            false,
        ),
        (
            r#"{"stopReason":"end_turn","usage":{"inputTokens":2,"outputTokens":3}}"#,
            true,
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let dir = tempfile::tempdir().unwrap();
        let launcher = dir.path().join("agent");
        let script = format!(
            r#"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test'}}
    elif method == 'session/prompt': result = json.loads({reported:?})
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':request['id'],'result':result}}), flush=True)
"#
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let driver = ConfinedAcpExecutor::new(
            AcpBackend::Cursor,
            launcher,
            dir.path().to_path_buf(),
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        let executor =
            noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(
                Arc::new(noko_clock::SystemClock),
            );
        let executor = if index % 2 == 0 {
            executor
                .with_cursor_acp_launcher(driver)
                .with_acp_session_token_limit(10)
        } else {
            executor
                .with_acp_session_token_limit(10)
                .with_cursor_acp_launcher(driver)
        };
        let mut session = executor
            .open_session(config(Vendor::CursorAcp), Arc::new(Client))
            .await
            .unwrap();
        assert!(matches!(
            executor
                .open_session(config(Vendor::CursorAcp), Arc::new(Client))
                .await,
            Err(AgentError::InvalidParams(_))
        ));
        let result = session
            .prompt(
                CancellationToken::new(),
                TurnInput {
                    prompt: "test".into(),
                    images: vec![],
                    output_schema: None,
                    model_override: None,
                    effort_override: None,
                },
                &Sink::default(),
            )
            .await;
        assert_eq!(result.is_ok(), succeeds, "{reported}");
        if let Ok(result) = result {
            assert_eq!(result.usage.unwrap().output_tokens, Some(3));
        }
        session.close().await.unwrap();
    }
}

#[tokio::test]
async fn budgeted_dispatch_rejects_unmetered_vendor_and_zero_limit() {
    let executor = noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(
        Arc::new(noko_clock::SystemClock),
    )
    .with_acp_session_token_limit(10);
    assert!(matches!(
        executor
            .open_session(config(Vendor::Codex), Arc::new(Client))
            .await,
        Err(AgentError::InvalidParams(_))
    ));
    let executor = noko_ai_agents::driver::dispatch::MultiVendorExecutor::with_default_transport(
        Arc::new(noko_clock::SystemClock),
    )
    .with_acp_session_token_limit(0);
    assert!(matches!(
        executor
            .open_session(config(Vendor::CursorAcp), Arc::new(Client))
            .await,
        Err(AgentError::InvalidParams(_))
    ));
}

#[tokio::test]
async fn budget_cancels_on_cumulative_usage_update() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    let marker = dir.path().join("cancelled");
    let script = format!(
        r#"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test'}}
    elif method == 'session/prompt':
        print(json.dumps({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':'test','update':{{'sessionUpdate':'usage_update','usage':{{'inputTokens':7,'outputTokens':4}}}}}}}}), flush=True)
        cancelled = json.loads(sys.stdin.readline())
        if cancelled.get('method') == 'session/cancel': open({marker:?}, 'w').write('cancelled')
        break
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':request['id'],'result':result}}), flush=True)
"#,
        marker = marker.to_str().unwrap()
    );
    std::fs::write(&launcher, script).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap()
    .with_token_limit(10);
    let mut session = executor
        .open_session(config(Vendor::CursorAcp), Arc::new(Client))
        .await
        .unwrap();
    let result = session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "test".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink::default(),
        )
        .await;
    assert!(matches!(result, Err(AgentError::Process(_))));
}

#[tokio::test]
async fn unbudgeted_session_accepts_other_usage_formats() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    std::fs::write(&launcher, r#"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test'}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'usage_update','usage':{'used':500,'size':1000}}}}), flush=True)
        result = {'stopReason':'end_turn','usage':{'used':500,'size':1000}}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}), flush=True)
"#).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().to_path_buf(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut session = executor
        .open_session(config(Vendor::CursorAcp), Arc::new(Client))
        .await
        .unwrap();
    let result = session
        .prompt(
            CancellationToken::new(),
            TurnInput {
                prompt: "test".into(),
                images: vec![],
                output_schema: None,
                model_override: None,
                effort_override: None,
            },
            &Sink::default(),
        )
        .await
        .unwrap();
    assert!(result.usage.is_none());
    session.close().await.unwrap();
}

#[path = "acp_external/handoff_size.rs"]
mod handoff_size;

struct WaitingQuestion(Arc<std::sync::atomic::AtomicBool>);
impl ClientHandle for WaitingQuestion {
    fn request_permission(
        &self,
        _: CancellationToken,
        _: PermissionPrompt,
    ) -> BoxFuture<'_, PermissionDecision> {
        Box::pin(async { PermissionDecision::Cancelled })
    }
    fn request_question(
        &self,
        cancel: CancellationToken,
        _: String,
        _: Vec<String>,
    ) -> BoxFuture<'_, Option<String>> {
        Box::pin(async move {
            cancel.cancelled().await;
            self.0.store(true, std::sync::atomic::Ordering::SeqCst);
            None
        })
    }
}

#[tokio::test]
async fn peer_cancellation_interrupts_pending_question() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion':1}
    elif method == 'session/new': result = {'sessionId':'test'}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','id':88,'method':'session/request_question','params':{'sessionId':'test','prompt':'continue?','options':[]}}), flush=True)
        print(json.dumps({'jsonrpc':'2.0','method':'$/cancel_request','params':{'requestId':88}}), flush=True)
        reply = json.loads(sys.stdin.readline())
        assert reply['error']['code'] == -32800
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let seen = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut c = config(Vendor::CursorAcp);
    c.permissions = PermissionMode::Ask;
    let mut session = executor
        .open_session(c, Arc::new(WaitingQuestion(seen.clone())))
        .await
        .unwrap();
    let input = TurnInput {
        prompt: "test".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(3),
        session.prompt(CancellationToken::new(), input, &Sink::default()),
    )
    .await;
    assert!(
        result.is_ok(),
        "peer cancellation must unblock the question"
    );
    assert!(result.unwrap().is_ok());
    assert!(seen.load(std::sync::atomic::Ordering::SeqCst));
    session.close().await.unwrap();
}

#[tokio::test]
async fn active_turn_outlives_legacy_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().join("agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys, time
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion':1}
    elif method == 'session/new': result = {'sessionId':'test'}
    elif method == 'session/prompt':
        def chunk(text):
            print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':text}}}}), flush=True)
        chunk('before')
        time.sleep(122)
        chunk('after')
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        launcher,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let mut session = executor
        .open_session(config(Vendor::CursorAcp), Arc::new(Client))
        .await
        .unwrap();
    let input = TurnInput {
        prompt: "test".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    };
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(135),
        session.prompt(CancellationToken::new(), input, &Sink::default()),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result.result_text, "beforeafter");
    session.close().await.unwrap();
}
