use std::{
    path::Path,
    process::{Command, Output},
};

fn fixture() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/overrides")
}
fn run(root: &Path, args: &[&str]) -> Output {
    let store = root.canonicalize().unwrap().join("sessions");
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", root.canonicalize().unwrap())
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(root.canonicalize().unwrap())
        .args(args)
        .args(["--session-store", store.to_str().unwrap()])
        .output()
        .unwrap()
}
fn execute(root: &Path, scenario: &str, args: &[&str]) -> Output {
    let fixture = fixture();
    let scenario = fixture.join(scenario);
    let store = root.canonicalize().unwrap().join("sessions");
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
    command
        .env("HOME", root.canonicalize().unwrap())
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(root.canonicalize().unwrap())
        .args([
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
        ])
        .args(args)
        .args(["--session-store", store.to_str().unwrap()])
        .output()
        .unwrap()
}
#[test]
fn run_entry_step_starts_at_named_step() {
    let home = tempfile::tempdir().unwrap();
    let output = execute(
        home.path(),
        "scenario.json",
        &["--entry-step", "two", "--output", "json"],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(result["sessionId"].is_string());
    assert_eq!(result["session"]["sessionId"], result["sessionId"]);
    assert_eq!(result["rootOutput"], result["output"]);
    assert_eq!(result["rootOutput"]["value"], 2);
    let list = run(
        home.path(),
        &[
            "session",
            "step-runs",
            result["sessionId"].as_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        list.status.success(),
        "{}",
        String::from_utf8_lossy(&list.stderr)
    );
    let text = String::from_utf8_lossy(&list.stdout);
    assert!(text.contains("two") && !text.contains("\"one\""), "{text}");
}
#[test]
fn run_json_reports_contract_error_class() {
    let home = tempfile::tempdir().unwrap();
    let scenario = home.path().join("refusal.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"one":[{"error":"adapter: insufficient-credits"}],"two":[{"output":{}}]}}"#,
    )
    .unwrap();
    let output = execute(
        home.path(),
        scenario.to_str().unwrap(),
        &["--output", "json"],
    );
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    let error: serde_json::Value = serde_json::from_slice(&output.stderr)
        .unwrap_or_else(|_| panic!("stderr: {}", String::from_utf8_lossy(&output.stderr)));
    assert_eq!(error["error_class"], "insufficient-credits");
}

fn assert_contract_error_class(class: &str) {
    let home = tempfile::tempdir().unwrap();
    let scenario = home.path().join("scenario.json");
    std::fs::write(&scenario, serde_json::json!({"mode":"strict","nodes":{"one":[{"error":format!("adapter: {class}")}],"two":[{"output":{}}]}}).to_string()).unwrap();
    let output = execute(
        home.path(),
        scenario.to_str().unwrap(),
        &["--output", "json"],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let error: serde_json::Value = serde_json::from_slice(&output.stderr)
        .unwrap_or_else(|_| panic!("stderr: {}", String::from_utf8_lossy(&output.stderr)));
    assert_eq!(
        error["error_class"],
        if class == "permission-refused" {
            "permission_refused"
        } else {
            class
        }
    );
}

#[test]
fn run_json_reports_refusal_error_class() {
    assert_contract_error_class("refusal");
}

#[cfg(unix)]
#[test]
fn run_json_reports_acp_stop_reason_refusal() {
    use std::os::unix::fs::PermissionsExt;

    let home = tempfile::Builder::new()
        .prefix("nk-acp-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let root = home.path().canonicalize().unwrap();
    let launcher = root.join("agent");
    let marker = root.join("prompted");
    let trace = root.join("trace");
    let script = format!(
        r#"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request.get('method')
    open({trace}, 'a').write(str(method) + '\n')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test', 'models': {{'currentModelId': 'auto', 'availableModels': []}}}}
    elif method == 'session/set_model': result = {{}}
    elif method == 'session/prompt':
        open({marker}, 'w').write('prompted')
        result = {{'stopReason': 'refusal'}}
    else: continue
    print(json.dumps({{'jsonrpc':'2.0', 'id':request['id'], 'result':result}}), flush=True)
"#,
        marker = serde_json::to_string(marker.to_str().unwrap()).unwrap(),
        trace = serde_json::to_string(trace.to_str().unwrap()).unwrap()
    );
    std::fs::write(&launcher, script).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/features/acp/fixtures/cursor/noko/synthetic-agent");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", &root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .env("NOKO_PARITY_MODE", "1")
        .env("NOKO_CURSOR_ACP_CONFINED_LAUNCHER", &launcher)
        .env("NOKO_CURSOR_ACP_WORKING_DIR", &root)
        .current_dir(&root)
        .arg("run")
        .arg(workflow)
        .arg("--session-store")
        .arg(root.join("sessions"))
        .args(["--output", "json", "--timeout-ms", "15000"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        marker.exists(),
        "agent prompt was not reached: {}; trace: {:?}",
        String::from_utf8_lossy(&output.stderr),
        std::fs::read_to_string(trace)
    );
    let error: serde_json::Value = serde_json::from_slice(&output.stderr)
        .unwrap_or_else(|_| panic!("stderr: {}", String::from_utf8_lossy(&output.stderr)));
    assert_eq!(error["error_class"], "refusal");
}

#[cfg(unix)]
#[test]
fn acp_permission_denial_follows_final_stop_reason() {
    use std::os::unix::fs::PermissionsExt;
    for reason in ["end_turn", "cancelled"] {
        let home = tempfile::Builder::new()
            .prefix("nk-acp-")
            .tempdir_in("/private/tmp")
            .unwrap();
        let root = home.path().canonicalize().unwrap();
        let launcher = root.join("agent");
        let script = format!(
            r##"#!/usr/bin/python3
import json, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test', 'models': {{'currentModelId': 'auto', 'availableModels': []}}}}
    elif method == 'session/set_model': result = {{}}
    elif method == 'session/prompt':
        print(json.dumps({{'jsonrpc':'2.0','id':99,'method':'session/request_permission','params':{{'sessionId':'test','toolCall':{{'toolCallId':'t','title':'synthetic tool','kind':'execute','rawInput':{{'secret':'do-not-record'}}}},'options':[]}}}}), flush=True)
        response = json.loads(sys.stdin.readline())
        assert response['result']['outcome']['outcome'] == 'cancelled'
        result = {{'stopReason':'{reason}'}}
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':request['id'],'result':result}}), flush=True)
"##
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let workflow = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("testdata/parity/features/acp/fixtures/cursor/noko/synthetic-agent");
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .env("NOKO_PARITY_MODE", "1")
            .env("NOKO_CURSOR_ACP_CONFINED_LAUNCHER", &launcher)
            .env("NOKO_CURSOR_ACP_WORKING_DIR", &root)
            .current_dir(&root)
            .arg("run")
            .arg(workflow)
            .arg("--session-store")
            .arg(root.join("sessions"))
            .args(["--output", "json", "--timeout-ms", "15000"])
            .output()
            .unwrap();
        if reason == "end_turn" {
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        } else {
            assert_eq!(output.status.code(), Some(1));
            let error: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
            assert_eq!(error["error_class"], "permission_refused");
        }
        let db =
            noko_store_sqlite::Connection::open(root.join("sessions/runtime-message-log.sqlite"))
                .unwrap();
        let receipt: String = db.query_row(
            "SELECT event_json FROM workflow_backend_event_receipts WHERE json_extract(event_json, '$.kind') = 'permission_denied'",
            [], |row| row.get(0),
        ).unwrap();
        let event: serde_json::Value = serde_json::from_str(&receipt).unwrap();
        assert_eq!(event["toolName"], "execute");
        assert_eq!(event["requestId"], 99);
        assert!(!receipt.contains("do-not-record"));
    }
}

#[test]
fn run_json_reports_permission_refused_error_class() {
    assert_contract_error_class("permission-refused");
}
#[test]
fn run_entry_step_preserves_controls_for_frames_and_timeout() {
    let home = tempfile::tempdir().unwrap();
    let output = execute(
        home.path(),
        "delayed-two.json",
        &[
            "--entry-step",
            "two",
            "--output",
            "jsonl",
            "--timeout-ms",
            "700",
            "--agent-silence-warning-ms",
            "300",
            "--agent-silence-monitor-interval-ms",
            "100",
        ],
    );
    assert_eq!(
        output.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let frames: Vec<serde_json::Value> = String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert!(
        frames
            .iter()
            .any(|frame| frame["type"] == "session.started"),
        "{frames:?}"
    );
    assert!(
        frames
            .iter()
            .any(|frame| frame["type"] == "agentSilenceWarning" && frame["stepId"] == "two"),
        "{frames:?}"
    );
}
#[test]
fn run_rejects_conflicting_overrides() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec!["--retry-failed-step"],
        vec!["--entry-step", "one", "--resume-session-id", "id"],
        vec!["--disable-default-loop-guard", "--max-steps", "2"],
        vec!["--disable-default-loop-guard", "--max-loop-iterations", "2"],
        vec!["--agent-silence-warning-ms", "0"],
        vec!["--agent-silence-monitor-interval-ms", "99"],
        vec![
            "--agent-silence-warning-ms",
            "100",
            "--agent-silence-monitor-interval-ms",
            "101",
        ],
    ] {
        let output = execute(home.path(), "scenario.json", &args);
        assert_eq!(
            output.status.code(),
            Some(2),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
fn silence(warning: &str) -> Vec<serde_json::Value> {
    let home = tempfile::tempdir().unwrap();
    let output = execute(
        home.path(),
        "delayed.json",
        &[
            "--output",
            "jsonl",
            "--agent-silence-warning-ms",
            warning,
            "--agent-silence-monitor-interval-ms",
            "100",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}
#[test]
fn run_agent_silence_warning_emitted_in_jsonl() {
    let frames = silence("300");
    let warnings: Vec<_> = frames
        .iter()
        .filter(|frame| frame["type"] == "agentSilenceWarning")
        .collect();
    assert_eq!(warnings.len(), 1, "{frames:?}");
    assert_eq!(warnings[0]["stepId"], "one");
}
#[test]
fn run_agent_silence_quiet_below_threshold() {
    let frames = silence("5000");
    assert!(
        !frames
            .iter()
            .any(|frame| frame["type"] == "agentSilenceWarning")
    );
}

fn failed_session(root: &Path, budget: bool) -> String {
    let mut args = vec!["--output", "json"];
    if budget {
        args.extend(["--max-steps", "1"]);
    }
    let output = execute(
        root,
        if budget {
            "scenario.json"
        } else {
            "missing.json"
        },
        &args,
    );
    assert_eq!(
        output.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let listed = run(root, &["session", "list", "--output", "json"]);
    let value: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    value[0]["sessionId"].as_str().unwrap().to_owned()
}
fn snapshot(root: &Path, id: &str) -> noko_session::SessionSnapshot {
    let output = run(root, &["session", "export", id, "--output", "json"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}
fn destination(
    root: &Path,
    id: &str,
    operation: &[&str],
) -> (String, noko_session::SessionSnapshot) {
    let fixture = fixture();
    let scenario = fixture.join("missing.json");
    let mut args = vec!["session"];
    args.extend_from_slice(operation);
    args.push(id);
    if operation == ["rerun"] {
        args.push("two");
    }
    args.extend([
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--workflow-definition-dir",
        fixture.parent().unwrap().to_str().unwrap(),
    ]);
    if operation == ["rerun"] {
        args.push("--preserve-history");
    } else {
        args.extend(["--retry-failed-step", "--output", "json"]);
    }
    let output = run(root, &args);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap_or_else(|error| {
        panic!(
            "missing destination: {error}; stderr: {}",
            String::from_utf8_lossy(&output.stderr)
        )
    });
    let new_id = value["sessionId"]
        .as_str()
        .filter(|id| !id.is_empty())
        .expect("non-empty destination sessionId")
        .to_owned();
    if operation == ["resume"] {
        assert_eq!(
            output.status.code(),
            Some(1),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    } else {
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    assert_ne!(new_id, id);
    let state = snapshot(root, &new_id);
    (new_id, state)
}
#[test]
fn session_resume_retry_failed_step_creates_preserved_rerun() {
    let home = tempfile::tempdir().unwrap();
    let id = failed_session(home.path(), false);
    let (_, state) = destination(home.path(), &id, &["resume"]);
    let source = snapshot(home.path(), &id);
    let original = source
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "one")
        .unwrap();
    let prefix = state
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "one")
        .unwrap();
    let retry = state
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "two")
        .unwrap();
    assert_eq!(prefix.accepted_output, original.accepted_output);
    assert!(prefix.imported_from().is_some());
    assert_eq!(retry.status, noko_session::ExecutionStatus::Failed);
}
#[test]
fn session_rerun_preserve_history_imports_prefix() {
    let home = tempfile::tempdir().unwrap();
    let id = failed_session(home.path(), false);
    let (_, state) = destination(home.path(), &id, &["rerun"]);
    let source = snapshot(home.path(), &id);
    let original = source
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "one")
        .unwrap();
    let prefix = state
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "one")
        .unwrap();
    let retry = state
        .executions
        .iter()
        .find(|e| e.step_id.as_str() == "two")
        .unwrap();
    assert_eq!(prefix.accepted_output, original.accepted_output);
    assert!(prefix.imported_from().is_some());
    assert_eq!(retry.status, noko_session::ExecutionStatus::Failed);
}
#[test]
fn session_resume_max_steps_extends_exhausted_budget() {
    let home = tempfile::tempdir().unwrap();
    let id = failed_session(home.path(), true);
    let fixture = fixture();
    let scenario = fixture.join("scenario.json");
    let output = run(
        home.path(),
        &[
            "session",
            "resume",
            &id,
            "--max-steps",
            "2",
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--workflow-definition-dir",
            fixture.parent().unwrap().to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["sessionId"], id);
    let state = snapshot(home.path(), &id);
    assert_eq!(state.metadata["_nokoRecoveryWitness"]["maxSteps"], 2);
    assert!(state.executions.iter().any(|e| e.step_id.as_str() == "two"));
}

#[test]
fn session_continue_rejects_unsupported_options() {
    let home = tempfile::tempdir().unwrap();
    for (flag, value) in [
        ("--prompt-variant", Some("variant")),
        ("--continue-session", Some("session")),
        ("--resume-step-exec", Some("execution")),
        ("--follow", None),
    ] {
        let mut args = vec!["session", "continue", "session", flag];
        if let Some(value) = value {
            args.push(value);
        }
        let output = run(home.path(), &args);
        assert_eq!(
            output.status.code(),
            Some(2),
            "{flag}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[test]
fn session_rerun_max_steps_bounds_destination() {
    let home = tempfile::tempdir().unwrap();
    let id = failed_session(home.path(), false);
    let fixture = fixture();
    let scenario = fixture.join("scenario.json");
    let output = run(
        home.path(),
        &[
            "session",
            "rerun",
            &id,
            "one",
            "--max-steps",
            "1",
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--workflow-definition-dir",
            fixture.parent().unwrap().to_str().unwrap(),
        ],
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout)
        .unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&output.stderr)));
    let dest = value["sessionId"].as_str().unwrap();
    let state = snapshot(home.path(), dest);
    assert_eq!(state.executions.len(), 1);
    assert_eq!(state.executions[0].step_id.as_str(), "one");
}

#[test]
fn session_resume_max_steps_rejected_for_live_session() {
    use noko_session::{SessionId, SessionStatus, SessionStore};
    let home = tempfile::tempdir().unwrap();
    let id = failed_session(home.path(), false);
    let store_path = home.path().canonicalize().unwrap().join("sessions");
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store_path).unwrap(),
    );
    let mut state = store.load(&SessionId::new(&id).unwrap()).unwrap();
    state.status = SessionStatus::Suspended;
    store.save(&state).unwrap();
    drop(store);
    let dir = fixture();
    let scenario = dir.join("missing.json");
    let output = run(
        home.path(),
        &[
            "session",
            "resume",
            &id,
            "--max-steps",
            "5",
            "--workflow-definition-dir",
            dir.parent().unwrap().to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
        ],
    );
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("immutable"));
}

fn suspended_projection(root: &Path) -> String {
    use noko_session::{SessionId, SessionStatus, SessionStore};
    let dir = fixture().join("continuation");
    let scenario = dir.join("scenario.json");
    let output = run(
        root,
        &[
            "run",
            dir.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--max-steps",
            "1",
            "--output",
            "json",
        ],
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout)
        .unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&output.stderr)));
    let id = result["sessionId"].as_str().unwrap().to_owned();
    let store_path = root.canonicalize().unwrap().join("sessions");
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store_path).unwrap(),
    );
    let mut state = store.load(&SessionId::new(&id).unwrap()).unwrap();
    state.status = SessionStatus::Suspended;
    store.save(&state).unwrap();
    id
}
fn continue_with_message(root: &Path, id: &str) -> Output {
    let dir = fixture().join("continuation");
    let scenario = dir.join("scenario.json");
    run(
        root,
        &[
            "session",
            "continue",
            id,
            "--message-json",
            r#"{"answer":42}"#,
            "--workflow-definition-dir",
            dir.parent().unwrap().to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
        ],
    )
}
#[test]
fn session_continue_delivers_message_json() {
    let home = tempfile::tempdir().unwrap();
    let id = suspended_projection(home.path());
    let output = continue_with_message(home.path(), &id);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let state = snapshot(home.path(), &id);
    assert!(
        state
            .messages
            .iter()
            .any(|m| m.payload == serde_json::json!({"continuation":{"answer":42}}))
    );
}
#[test]
fn session_continue_is_idempotent() {
    let home = tempfile::tempdir().unwrap();
    let id = suspended_projection(home.path());
    let first = continue_with_message(home.path(), &id);
    assert!(
        first.status.success(),
        "{}",
        String::from_utf8_lossy(&first.stderr)
    );
    let second = continue_with_message(home.path(), &id);
    assert!(
        second.status.success(),
        "{}",
        String::from_utf8_lossy(&second.stderr)
    );
    let state = snapshot(home.path(), &id);
    assert_eq!(
        state
            .messages
            .iter()
            .filter(|m| m.payload == serde_json::json!({"continuation":{"answer":42}}))
            .count(),
        1
    );
}
