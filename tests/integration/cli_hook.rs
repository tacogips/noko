use std::process::Command;

#[test]
fn hook_codex_reports_session_start_capture() {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join("payload.json");
    std::fs::write(
        &path,
        r#"{"session_id":"example-session","hook_event_name":"SessionStart","cwd":"."}"#,
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["hook", "codex", path.to_str().unwrap()])
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_HOOK_RECORDING", "required")
        .env("NOKO_WORKFLOW_ID", "workflow")
        .env("NOKO_WORKFLOW_EXECUTION_ID", "execution")
        .env("NOKO_NODE_ID", "node")
        .env("NOKO_NODE_EXEC_ID", "node-execution")
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        result,
        serde_json::json!({"command":"codex","scope":"hook","status":"ok","target":path.to_str().unwrap(),"records":["vendor=codex","event=SessionStart","agentSessionId=example-session"]})
    );
}

#[test]
fn hook_skipped_capture_reports_no_records() {
    let home = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["hook", "codex", "--dry-run"])
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_HOOK_RECORDING", "off")
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "skipped");
    assert_eq!(result["records"], serde_json::json!([]));
}

#[test]
fn hook_four_vendors_parse() {
    for vendor in ["codex", "claude", "cursor", "gemini"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["hook", vendor, "--dry-run"])
            .env("NOKO_HOOK_RECORDING", "off")
            .output()
            .expect("run hook");
        assert!(output.status.success(), "{vendor}: {:?}", output);
    }
}

#[test]
fn hook_unknown_vendor_usage() {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["hook", "unknown", "--dry-run"])
        .output()
        .expect("run hook");
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn hook_default_recording_writes_capture() {
    let home = tempfile::tempdir().expect("home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["hook", "codex", "--dry-run"])
        .env("HOME", home.path())
        .env_remove("NOKO_HOOK_RECORDING")
        .env_remove("RIELA_HOOK_RECORDING")
        .env_remove("NOKO_HOOK_CAPTURE_RAW")
        .env_remove("RIELA_HOOK_CAPTURE_RAW")
        .env("NOKO_WORKFLOW_ID", "workflow")
        .env("NOKO_WORKFLOW_EXECUTION_ID", "execution")
        .env("NOKO_NODE_ID", "node")
        .env("NOKO_NODE_EXEC_ID", "node-execution")
        .output()
        .expect("run hook");
    assert!(output.status.success(), "{output:?}");
    let path = home.path().join(".noko/nokoapp/hooks/captures.jsonl");
    let contents = std::fs::read_to_string(path).expect("capture recorded");
    let capture: serde_json::Value = serde_json::from_str(&contents).expect("capture json");
    assert_eq!(capture["vendor"], "codex");
    assert_eq!(capture["event"], "SessionStart");
    assert_eq!(capture["context"]["workflow_id"], "workflow");
    assert_eq!(capture["payload"]["session_id"], "dry-run");
}

#[cfg(unix)]
#[test]
fn hook_rejects_symlink_capture_directory() {
    use std::os::unix::fs::symlink;
    let home = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let root = home.path().join(".noko/nokoapp");
    std::fs::create_dir_all(&root).unwrap();
    symlink(outside.path(), root.join("hooks")).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["hook", "codex", "--dry-run"])
        .env("HOME", home.path())
        .env("NOKO_HOOK_RECORDING", "required")
        .env_remove("RIELA_HOOK_RECORDING")
        .env("NOKO_WORKFLOW_ID", "workflow")
        .env("NOKO_WORKFLOW_EXECUTION_ID", "execution")
        .env("NOKO_NODE_ID", "node")
        .env("NOKO_NODE_EXEC_ID", "node-execution")
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(!outside.path().join("captures.jsonl").exists());
}
