#![cfg(unix)]

use noko_adapter::worker_exec::{execute_worker_request, validate_private_output};
use noko_sandbox::worker::{WorkerRecord, WorkerRequest};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn request(node: Value) -> WorkerRequest {
    serde_json::from_value(json!({
        "version": 4,
        "capabilities": ["validation-rejection"],
        "input": {
            "node": node,
            "promptText": "fixture",
            "arguments": {},
            "mergedVariables": {},
            "agentEnvironment": {},
            "executionIndex": 1
        },
        "supervisorMode": false
    }))
    .unwrap()
}

fn node(kind: &str, fields: Value) -> Value {
    let mut node = json!({"id":"fixture", "model":"fixture", "nodeType":kind});
    node.as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    node
}

#[tokio::test]
async fn worker_exec_command_returns_output() {
    // The script publishes the invocation it read and its Riela variables.
    let response = shell(
        r#"read -r line; printf '{"received":%s,"exec":"%s"}\n' "$line" "$RIELA_NODE_EXEC_ID""#,
    )
    .await;
    match response.terminal {
        WorkerRecord::Result { output, .. } => {
            assert_eq!(output.payload["received"]["nodeType"], "command");
            assert_eq!(output.payload["received"]["nodeId"], "fixture");
            assert_eq!(output.payload["received"]["executionIndex"], 1);
            assert_eq!(output.payload["exec"], "#1");
        }
        other => panic!(
            "unexpected terminal: {}",
            serde_json::to_string(&other).unwrap()
        ),
    }
}

async fn shell(script: &str) -> noko_sandbox::worker::WorkerResponse {
    let home = tempfile::tempdir().unwrap();
    let req = request(node(
        "command",
        json!({"command":{"executable":"/bin/sh", "arguments":["-c", script]}}),
    ));
    execute_worker_request(req, CancellationToken::new(), home.path()).await
}

#[tokio::test]
async fn worker_exec_command_output_follows_riela_framing() {
    match shell("true").await.terminal {
        WorkerRecord::Result { output, .. } => assert!(output.payload.is_empty()),
        other => panic!("{}", serde_json::to_string(&other).unwrap()),
    }
    for (script, code, message) in [
        ("echo hello", "invalid_output", "valid JSONL"),
        ("echo '{}'; echo '{}'", "invalid_output", "at most one"),
        (
            "echo '{\"a\":1}'; echo broke >&2; exit 4",
            "provider_error",
            "command node 'fixture' failed with exit code 4: broke",
        ),
    ] {
        let response = shell(script).await;
        let wire = serde_json::to_value(&response.terminal)
            .unwrap()
            .to_string();
        assert!(
            matches!(response.terminal, WorkerRecord::Failure { .. }),
            "{wire}"
        );
        assert!(wire.contains(message), "{script}: {wire}");
        let normalized = wire.to_lowercase().replace(['_', '-'], "");
        assert!(
            normalized.contains(&code.replace('_', "")),
            "{script}: {wire}"
        );
    }
}

#[tokio::test]
async fn worker_exec_unknown_kind_is_policy_blocked() {
    let home = tempfile::tempdir().unwrap();
    let response = execute_worker_request(
        request(node("not-a-kind", json!({}))),
        CancellationToken::new(),
        home.path(),
    )
    .await;
    match response.terminal {
        WorkerRecord::Failure { failure, .. } => {
            assert_eq!(
                serde_json::to_value(failure.code).unwrap(),
                "policy_blocked"
            );
            assert!(failure.message.contains("not-a-kind"));
        }
        other => panic!(
            "unexpected terminal: {}",
            serde_json::to_string(&other).unwrap()
        ),
    }
}

#[tokio::test]
async fn worker_exec_cancel_stops_command() {
    let home = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let marker = home.path().join("child.pid");
    let req = request(node(
        "command",
        json!({"command":{"executable":"/bin/sh", "arguments":["-c", "/bin/sh -c 'echo $$ > \"$1\"; exec /bin/sleep 30' sh \"$1\"; :", "sh", marker]}}),
    ));
    let execute = execute_worker_request(req, token.clone(), home.path());
    let cancel = async {
        let started = tokio::time::Instant::now();
        let pid = loop {
            if let Ok(pid) = std::fs::read_to_string(&marker) {
                break Some(pid.trim().to_owned());
            }
            if started.elapsed() >= std::time::Duration::from_secs(5) {
                break None;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        };
        token.cancel();
        pid
    };
    let (response, pid) = tokio::time::timeout(std::time::Duration::from_secs(12), async {
        tokio::join!(execute, cancel)
    })
    .await
    .expect("command did not stop after cancellation");
    assert!(matches!(response.terminal, WorkerRecord::Failure { .. }));
    let pid = pid.expect("child did not signal readiness");
    assert!(pid.parse::<u32>().is_ok(), "invalid child PID");
    let started = tokio::time::Instant::now();
    loop {
        let status = std::process::Command::new("/bin/kill")
            .args(["-0", &pid])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap();
        if !status.success() {
            break;
        }
        if started.elapsed() >= std::time::Duration::from_secs(3) {
            let _ = std::process::Command::new("/bin/kill")
                .args(["-KILL", &pid])
                .status();
            panic!("child survived cancellation");
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}

#[tokio::test]
async fn worker_exec_rejects_oversize_output() {
    let home = tempfile::tempdir().unwrap();
    let req = request(node(
        "command",
        json!({"command":{"executable":"/usr/bin/head", "arguments":["-c", "67108865", "/dev/zero"]}}),
    ));
    let response = execute_worker_request(req, CancellationToken::new(), home.path()).await;
    assert!(
        matches!(response.terminal, WorkerRecord::Failure { failure, .. } if failure.code == noko_sandbox::worker::WorkerFailureCode::InvalidOutput)
    );
}

#[test]
fn worker_exec_private_output_checks_schema() {
    let schema = json!({"type":"object", "properties":{"ok":{"type":"boolean"}}, "required":["ok"], "additionalProperties":false});
    assert!(validate_private_output(
        &schema,
        json!({"ok":true}).as_object().unwrap()
    ));
    assert!(!validate_private_output(
        &schema,
        json!({"ok":"yes"}).as_object().unwrap()
    ));
    assert!(!validate_private_output(
        &schema,
        json!({}).as_object().unwrap()
    ));
    assert!(!validate_private_output(
        &schema,
        json!({"ok":true,"extra":"private"}).as_object().unwrap()
    ));
}

#[tokio::test]
async fn worker_exec_unavailable_kinds_are_policy_blocked() {
    let home = tempfile::tempdir().unwrap();
    for kind in ["plugin", "scenario"] {
        let response = execute_worker_request(
            request(node(kind, json!({}))),
            CancellationToken::new(),
            home.path(),
        )
        .await;
        match response.terminal {
            WorkerRecord::Failure { failure, .. } => {
                assert_eq!(
                    failure.code,
                    noko_sandbox::worker::WorkerFailureCode::PolicyBlocked
                );
                assert_eq!(
                    failure.message,
                    format!("node worker {kind} execution is unavailable")
                );
            }
            _ => panic!("expected policy failure"),
        }
    }
}
