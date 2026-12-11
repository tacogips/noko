//! Resume and continue of a completed session report it, as Riela does.
use serde_json::Value;
use std::process::{Command, Output};

#[test]
fn resume_and_continue_of_a_completed_session_report_the_terminal_state() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let workflow = root.join("defs/synthetic-worker");
    std::fs::create_dir_all(workflow.join("nodes")).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"synthetic-worker","nodes":[{"id":"main","kind":"agent"}],"steps":[{"id":"main","nodeId":"main"}]}"#,
    )
    .unwrap();
    std::fs::write(
        workflow.join("nodes/node-main.json"),
        r#"{"id":"main","nodeType":"agent","executionBackend":"codex-agent","model":"synthetic","promptTemplate":"Return the result."}"#,
    )
    .unwrap();
    std::fs::write(
        root.join("scenario.json"),
        r#"{"mode":"strict","nodes":{"main":[{"output":{"result":"done"}}]}}"#,
    )
    .unwrap();
    let run = |args: &[&str]| -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let json = |output: &Output| -> Value { serde_json::from_slice(&output.stdout).unwrap() };
    let first = run(&[
        "workflow",
        "run",
        "synthetic-worker",
        "--workflow-definition-dir",
        "defs",
        "--mock-scenario",
        "scenario.json",
        "--session-store",
        "sessions",
        "--output",
        "json",
    ]);
    assert!(first.status.success(), "{first:?}");
    let id = json(&first)["sessionId"].as_str().unwrap().to_owned();
    // The definition is not needed to report a finished session.
    std::fs::remove_dir_all(root.join("defs")).unwrap();
    for action in ["resume", "continue"] {
        let output = run(&[
            "session",
            action,
            &id,
            "--session-store",
            "sessions",
            "--output",
            "json",
        ]);
        assert!(output.status.success(), "{action}: {output:?}");
        let reply = json(&output);
        assert_eq!(reply["type"], "resume_result", "{action}: {reply}");
        assert_eq!(reply["status"], "completed", "{action}: {reply}");
        assert_eq!(reply["sessionId"], id.as_str());
        assert_eq!(reply["exitCode"], 0);
        assert_eq!(
            reply.as_object().unwrap().keys().collect::<Vec<_>>(),
            [
                "exitCode",
                "recovery",
                "sessionId",
                "sourceSessionId",
                "status",
                "type"
            ],
            "{action}: {reply}"
        );
        assert_eq!(reply["recovery"]["entryMode"], "resume");
    }
    let text = run(&["session", "resume", &id, "--session-store", "sessions"]);
    assert!(text.status.success(), "{text:?}");
    assert_eq!(
        String::from_utf8_lossy(&text.stdout),
        format!("session {id} is already completed\n")
    );
}
