#![cfg(unix)]
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Command, Output, Stdio},
};

const NODE_REQUEST: &str = r#"{"version":4,"capabilities":["validation-rejection"],"input":{"node":{"id":"fixture","model":"fixture-model","executionBackend":"officialOpenAISDK"},"promptText":"invented","arguments":{},"mergedVariables":{},"agentEnvironment":{},"executionIndex":1},"supervisorMode":false}"#;

fn guest() -> (tempfile::TempDir, std::path::PathBuf) {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    fs::create_dir(&home).unwrap();
    for path in [&root, &home] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    (temp, home)
}
fn run(mode: &str, home: &Path, input: &str) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .arg(mode)
        .env_clear()
        .env("HOME", home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    child.wait_with_output().unwrap()
}
fn private_request(root: &Path, name: &str) -> String {
    let deadline = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs_f64()
        - 978_307_200.0
        + 60.0;
    format!(
        "{}\n",
        json!({"version":3,"plan":{"workflowId":name,"definitionRoot":root,"variables":{},"outputSchema":{"type":"object"}},"deadline":deadline,"environment":{},"credentials":[],"capabilities":[{"backend":"synthetic","model":"different-model"}]})
    )
}
#[test]
fn node_worker_refuses_non_guest_home() {
    let temp = tempfile::tempdir().unwrap();
    let result = run("__noko-node-worker", temp.path(), NODE_REQUEST);
    assert_eq!(result.status.code(), Some(112));
    assert!(result.stdout.is_empty());
}
#[test]
fn node_worker_malformed_stdin_is_protocol_error() {
    let (_temp, home) = guest();
    let result = run("__noko-node-worker", &home, "invalid");
    assert_eq!(result.status.code(), Some(1));
    assert!(result.stdout.is_empty());
}
#[test]
fn node_worker_runs_command_node() {
    let (_temp, home) = guest();
    let mut request: Value = serde_json::from_str(NODE_REQUEST).unwrap();
    request["input"]["node"]["nodeType"] = json!("command");
    request["input"]["node"]["command"] =
        json!({"executable":"/bin/echo", "arguments":["{\"greeting\":\"hello\"}"]});
    let result = run("__noko-node-worker", &home, &request.to_string());
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let records: Vec<Value> = result
        .stdout
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
        .map(|line| serde_json::from_slice(line).unwrap())
        .collect();
    let reply = records.last().unwrap();
    assert_eq!(reply["kind"], "result", "{reply}");
    assert_eq!(reply["output"]["payload"], json!({"greeting":"hello"}));
}
#[test]
fn private_worker_malformed_stdin_is_protocol_error() {
    let (_temp, home) = guest();
    let result = run("__noko-private-workflow-worker", &home, "invalid\n");
    assert_eq!(result.status.code(), Some(2));
    assert!(result.stdout.is_empty());
}
#[test]
fn private_worker_unknown_definition_replies_failure() {
    let (temp, home) = guest();
    let result = run(
        "__noko-private-workflow-worker",
        &home,
        &private_request(temp.path(), "unknown"),
    );
    assert!(result.status.success());
    let reply: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(reply["kind"], "failure");
    assert_eq!(reply["failure"]["code"], "provider_error");
}
#[test]
fn private_worker_runs_plan_and_replies_result() {
    let (temp, home) = guest();
    let root = temp.path().canonicalize().unwrap();
    let definition = root.join("fixture");
    fs::create_dir(&definition).unwrap();
    fs::write(definition.join("workflow.json"), json!({"id":"fixture","nodes":[{"id":"compose","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"compose","nodeId":"compose"}]}).to_string()).unwrap();
    let result = run(
        "__noko-private-workflow-worker",
        &home,
        &private_request(&root, "fixture"),
    );
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let reply: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(reply["kind"], "result", "{reply}");
    assert_eq!(reply["output"]["model"], "fixture");
    assert_eq!(reply["output"]["payload"], json!({"ok": true}));

    let mut request: Value = serde_json::from_str(&private_request(&root, "fixture")).unwrap();
    request["plan"]["outputSchema"] = json!({"type":"object", "required":["missing"]});
    let result = run(
        "__noko-private-workflow-worker",
        &home,
        &format!("{request}\n"),
    );
    assert!(result.status.success());
    let reply: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(reply["kind"], "failure");
    assert_eq!(reply["failure"]["code"], "provider_error");
}

#[test]
fn private_worker_rejects_invalid_plan_before_execution() {
    let (temp, home) = guest();
    let mut request: Value =
        serde_json::from_str(&private_request(temp.path(), "unknown")).unwrap();
    request["plan"]["maxSteps"] = json!(0);
    let result = run(
        "__noko-private-workflow-worker",
        &home,
        &format!("{request}\n"),
    );
    assert_eq!(result.status.code(), Some(2));
    assert!(result.stdout.is_empty());
}

#[test]
fn private_worker_expired_deadline_replies_timeout() {
    let (temp, home) = guest();
    let mut request: Value =
        serde_json::from_str(&private_request(temp.path(), "unknown")).unwrap();
    request["deadline"] = json!(0);
    let result = run(
        "__noko-private-workflow-worker",
        &home,
        &format!("{request}\n"),
    );
    assert!(result.status.success());
    let reply: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(reply["failure"]["code"], "timeout");
}

#[test]
fn hidden_worker_signal_cancels_read() {
    use std::io::{BufRead, BufReader, Read};
    for mode in ["__noko-private-workflow-worker", "__noko-node-worker"] {
        for signal in ["-INT", "-TERM"] {
            let (_temp, home) = guest();
            let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
                .arg(mode)
                .env_clear()
                .env("HOME", &home)
                .env("NOKO_WORKER_READY_NOTIFY", "1")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            child.stdin.as_mut().unwrap().write_all(b" ").unwrap();
            let stderr = child.stderr.take().unwrap();
            let (ready_tx, ready_rx) = std::sync::mpsc::channel();
            let reader = std::thread::spawn(move || {
                let mut ready = String::new();
                let mut stderr = BufReader::new(stderr);
                let result = stderr.read_line(&mut ready).map(|_| ready);
                let _ = ready_tx.send(result);
                let mut remaining = Vec::new();
                let _ = stderr.read_to_end(&mut remaining);
            });
            let ready = match ready_rx.recv_timeout(std::time::Duration::from_secs(30)) {
                Ok(result) => result.unwrap(),
                Err(error) => {
                    child.kill().unwrap();
                    child.wait().unwrap();
                    reader.join().unwrap();
                    panic!("worker readiness failed: {error}");
                }
            };
            assert_eq!(ready.trim(), "noko worker ready");
            let start = std::time::Instant::now();
            assert!(
                Command::new("kill")
                    .args([signal, &child.id().to_string()])
                    .status()
                    .unwrap()
                    .success()
            );
            while child.try_wait().unwrap().is_none()
                && start.elapsed() < std::time::Duration::from_secs(3)
            {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            let status = match child.try_wait().unwrap() {
                Some(status) => status,
                None => {
                    child.kill().unwrap();
                    child.wait().unwrap();
                    panic!("worker did not stop while stdin remained open")
                }
            };
            reader.join().unwrap();
            assert_eq!(status.code(), Some(130));
            assert!(start.elapsed() < std::time::Duration::from_secs(3));
        }
    }
}
