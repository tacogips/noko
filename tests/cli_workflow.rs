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

/// Riela rejects a conditionally routed agent node without an output schema at
/// validation (`WorkflowValidation.swift`), including a literal `true` label.
#[test]
fn workflow_validate_requires_a_schema_for_conditional_agent_routes() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let bundle = root.join("conditional");
    std::fs::create_dir_all(bundle.join("nodes")).unwrap();
    std::fs::write(
        bundle.join("workflow.json"),
        serde_json::to_vec(&serde_json::json!({
            "workflowId": "conditional",
            "defaults": {"nodeTimeoutMs": 1000},
            "entryStepId": "review",
            "nodes": [
                {"id": "review-node", "nodeFile": "nodes/review.json"},
                {"id": "done-node", "nodeFile": "nodes/done.json"}
            ],
            "steps": [
                {"id": "review", "nodeId": "review-node",
                 "transitions": [{"toStepId": "done", "label": "true"}]},
                {"id": "done", "nodeId": "done-node"}
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    let node = |id: &str, schema: bool| {
        let mut node = serde_json::json!({"id": id, "executionBackend": "codex-agent",
            "model": "gpt-5.5", "promptTemplate": "review"});
        if schema {
            node["output"] = serde_json::json!({"jsonSchema": {"type": "object"}});
        }
        serde_json::to_vec(&node).unwrap()
    };
    std::fs::write(bundle.join("nodes/done.json"), node("done-node", false)).unwrap();
    for (schema, valid) in [(false, false), (true, true)] {
        std::fs::write(
            bundle.join("nodes/review.json"),
            node("review-node", schema),
        )
        .unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["workflow", "validate"])
            .arg(&bundle)
            .args(["--output", "json"])
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert_eq!(output.status.success(), valid, "{output:?}");
        let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(report["valid"], valid, "{report}");
        if !valid {
            assert!(
                report["diagnostics"].to_string().contains("jsonSchema"),
                "{report}"
            );
        }
    }
}

#[test]
fn workflow_validate_checks_inline_agent_nodes_of_a_standalone_file() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("standalone.json");
    for (schema, valid) in [(false, false), (true, true)] {
        let mut review = serde_json::json!({"id": "review-node", "kind": "agent"});
        if schema {
            review["jsonSchema"] = serde_json::json!({"type": "object"});
        }
        std::fs::write(
            &file,
            serde_json::to_vec(&serde_json::json!({
                "id": "standalone",
                "nodes": [review, {"id": "done-node", "kind": "agent"}],
                "steps": [
                    {"id": "review", "nodeId": "review-node",
                     "transitions": [{"toStepId": "done", "label": "needs_work"}]},
                    {"id": "done", "nodeId": "done-node"}
                ]
            }))
            .unwrap(),
        )
        .unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["workflow", "validate"])
            .arg(&file)
            .args(["--output", "json"])
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap();
        assert_eq!(output.status.success(), valid, "{output:?}");
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).contains("missingSchema"),
            !valid,
            "{output:?}"
        );
    }
}

#[test]
fn workflow_create_from_a_riela_definition_stays_loadable() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let source = root.join(".noko/workflows/template");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"workflowId":"template","nodes":[]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let created = run(&["workflow", "create", "copied", "--source", "template"]);
    assert!(created.status.success(), "{created:?}");
    let destination = root.join(".noko/workflows/copied");
    let definition: serde_json::Value =
        serde_json::from_slice(&std::fs::read(destination.join("workflow.json")).unwrap()).unwrap();
    assert_eq!(definition["id"], "copied");
    assert!(definition.get("workflowId").is_none(), "{definition}");
    let inspected = run(&[
        "workflow",
        "inspect",
        destination.to_str().unwrap(),
        "--output",
        "json",
    ]);
    assert!(inspected.status.success(), "{inspected:?}");
    let report: serde_json::Value = serde_json::from_slice(&inspected.stdout).unwrap();
    assert_eq!(report["id"], "copied");
}
