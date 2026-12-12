#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;

#[test]
fn workflow_validate_reports_diagnostics() {
    let env = IsolatedNokoEnv::new();
    let workflow = env.root().join("workflow.json");
    std::fs::write(&workflow, b"{invalid").unwrap();
    let output = env
        .command()
        .args([
            "workflow",
            "validate",
            "--file",
            workflow.to_str().unwrap(),
            "--output",
            "json",
        ])
        .current_dir(env.root().to_path_buf())
        .output()
        .unwrap();
    assert!(!output.status.success());
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["valid"], false);
    assert!(!report["diagnostics"].as_array().unwrap().is_empty());
}

#[test]
fn workflow_inspect_reads_local_definition() {
    let env = IsolatedNokoEnv::new();
    let workflow = env.root().to_path_buf().join("fixture");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    env.register_workflow_path(&workflow);
    let output = env
        .command()
        .args(["workflow", "inspect", "fixture", "--output", "json"])
        .current_dir(env.root().to_path_buf())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(report["id"], "fixture");
}

#[test]
fn workflow_register_roundtrip() {
    let env = IsolatedNokoEnv::new();
    let root = env.root().to_path_buf();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"registered","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let output = env
        .command()
        .args([
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--output",
            "json",
        ])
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
    let env = IsolatedNokoEnv::new();
    let root = env.root().to_path_buf();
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
        let output = env
            .command()
            .args(["workflow", "validate", "--file"])
            .arg(&bundle)
            .args(["--output", "json"])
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
    let env = IsolatedNokoEnv::new();
    let root = env.root().to_path_buf();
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
        let output = env
            .command()
            .args(["workflow", "validate", "--file"])
            .arg(&file)
            .args(["--output", "json"])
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
    let env = IsolatedNokoEnv::new();
    let root = env.root().to_path_buf();
    let source = root.join("template-source");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"workflowId":"template","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    env.register_workflow_path(&source);
    let run = |args: &[&str]| {
        env.command()
            .args(args)
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let created = run(&["workflow", "create", "copied", "--source", "template"]);
    assert!(created.status.success(), "{created:?}");
    let destination = root.join("copied");
    let definition: serde_json::Value =
        serde_json::from_slice(&std::fs::read(destination.join("workflow.json")).unwrap()).unwrap();
    assert_eq!(definition["id"], "copied");
    assert!(definition.get("workflowId").is_none(), "{definition}");
    env.register_workflow_path(&destination);
    let inspected = run(&["workflow", "inspect", "copied", "--output", "json"]);
    assert!(inspected.status.success(), "{inspected:?}");
    let report: serde_json::Value = serde_json::from_slice(&inspected.stdout).unwrap();
    assert_eq!(report["id"], "copied");
}
