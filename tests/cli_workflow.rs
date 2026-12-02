use std::process::Command;

#[test]
fn workflow_validate_reports_diagnostics() {
    let dir = tempfile::tempdir().unwrap();
    let workflow = dir.path().join("workflow.json");
    std::fs::write(&workflow, b"{invalid").unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "workflow",
            "validate",
            workflow.to_str().unwrap(),
            "--output",
            "json",
        ])
        .env("HOME", dir.path().canonicalize().unwrap())
        .current_dir(dir.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(!output.status.success());
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["valid"], false);
    assert!(!report["diagnostics"].as_array().unwrap().is_empty());
}

#[test]
fn workflow_inspect_reads_local_definition() {
    let dir = tempfile::tempdir().unwrap();
    let workflow = dir.path().canonicalize().unwrap().join("fixture");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "workflow",
            "inspect",
            workflow.to_str().unwrap(),
            "--output",
            "json",
        ])
        .env("HOME", dir.path().canonicalize().unwrap())
        .current_dir(dir.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["id"], "fixture");
}

#[test]
fn workflow_register_roundtrip() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"registered","nodes":[]}"#,
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
            "--output",
            "json",
        ])
        .env("HOME", &root)
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["workflow_id"], "registered");
}
