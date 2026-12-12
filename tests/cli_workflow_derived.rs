//! `workflow validate` resolves a derived workflow's parent before validating.
#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::json;
use std::{fs, path::Path};

fn write(path: &Path, value: &serde_json::Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn validate(env: &IsolatedNokoEnv, reference: &Path) -> (bool, String) {
    let output = env
        .command()
        .args(["workflow", "validate", "--file"])
        .arg(reference)
        .output()
        .unwrap();
    (
        output.status.success(),
        format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        ),
    )
}

#[test]
fn derived_workflow_path_validates_against_its_installed_parent() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let derived = root.join("source/derived/workflow.json");
    write(
        &derived,
        &json!({"workflowId":"derived", "extends":{"workflowId":"base",
            "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}}),
    );
    let (valid, text) = validate(&env, &derived);
    assert!(
        !valid && text.contains("unknown parent workflow 'base'"),
        "{text}"
    );

    let base = root.join("source/base");
    write(
        &base.join("workflow.json"),
        &json!({"workflowId":"base", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}], "entryStepId":"worker"}),
    );
    write(
        &base.join("nodes/worker.json"),
        &json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
    );
    env.register_workflow_path(&base);
    let (valid, text) = validate(&env, &derived);
    assert!(valid, "{text}");

    write(
        &derived,
        &json!({"workflowId":"derived", "extends":{"workflowId":"base", "nodePatch":[]}}),
    );
    let (valid, text) = validate(&env, &derived);
    assert!(!valid && text.contains("/extends/nodePatch"), "{text}");
}

fn noko(env: &IsolatedNokoEnv, args: &[&str]) -> (bool, String, String) {
    let output = env.command().args(args).output().unwrap();
    (
        output.status.success(),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

/// Source bundles for a parent and derived child.
fn derived_project(root: &Path, worker: serde_json::Value, extends: serde_json::Value) {
    let base = root.join("source/base");
    write(
        &base.join("workflow.json"),
        &json!({"workflowId":"base", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}], "entryStepId":"worker"}),
    );
    write(&base.join("nodes/worker.json"), &worker);
    write(
        &root.join("source/derived/workflow.json"),
        &json!({"workflowId":"derived", "extends":extends}),
    );
}

#[test]
fn derived_workflow_always_validates_its_transformed_payloads() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let worker = json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt",
        "output":{"nativeStructuredOutput":true, "jsonSchema":{"type":"object"}}});
    derived_project(root, worker.clone(), json!({"workflowId":"base"}));
    let path = root.join("source/derived/workflow.json");
    env.register_workflow_path(&root.join("source/base"));
    env.register_workflow_path(&root.join("source/derived"));
    let (valid, out, err) = noko(&env, &["workflow", "validate", "derived"]);
    assert!(valid, "{out}{err}");
    let (valid, text) = validate(&env, &path);
    assert!(valid, "{text}");

    derived_project(
        root,
        worker,
        json!({"workflowId":"base",
            "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}),
    );
    let (valid, text) = validate(&env, &path);
    assert!(
        !valid && text.contains("native structured output requires a codex-agent backend"),
        "{text}"
    );
    let (ok, out, err) = noko(
        &env,
        &["workflow", "register", "--overwrite", "source/derived"],
    );
    assert!(
        !ok && err.contains("native structured output requires a codex-agent backend"),
        "{out}{err}"
    );
    let (valid, out, err) = noko(&env, &["workflow", "validate", "derived"]);
    assert!(valid, "{out}{err}");

    derived_project(
        root,
        json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt",
            "notAPayloadField":true}),
        json!({"workflowId":"base"}),
    );
    let (ok, out, err) = noko(
        &env,
        &["workflow", "register", "--overwrite", "source/base"],
    );
    assert!(!ok && err.contains("notAPayloadField"), "{out}{err}");
}

#[test]
fn derived_workflow_definition_show_and_export() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    derived_project(
        root,
        json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
        json!({"workflowId":"base", "agentNodePatch":{"model":"patched"}}),
    );
    env.register_workflow_path(&root.join("source/base"));
    env.register_workflow_path(&root.join("source/derived"));
    let definition = |action: &str, extra: &[&str]| {
        let mut args = vec!["workflow", "definition", action, "derived"];
        args.extend_from_slice(extra);
        args.extend_from_slice(&["--output", "json"]);
        noko(&env, &args)
    };

    let (ok, out, err) = definition("show", &[]);
    assert!(ok, "{out}{err}");
    let shown: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!(shown["runtime"]["workflow"]["id"], "derived");
    assert_eq!(
        shown["runtime"]["nodePayloads"]["worker"]["model"],
        "patched"
    );
    let declaration = shown["authoredFiles"]["workflow.json"].as_str().unwrap();
    let stored: serde_json::Value = serde_json::from_str(declaration).unwrap();
    assert_eq!(stored["id"], "derived");
    assert_eq!(stored["nodes"][0]["id"], "worker");
    assert_eq!(stored["steps"][0]["id"], "worker");
    assert!(stored.get("extends").is_none());
    assert_eq!(
        serde_json::to_string(&stored).unwrap().len(),
        declaration.len()
    );
    let node_file = shown["authoredFiles"]["nodes/worker.json"]
        .as_str()
        .unwrap();
    let node: serde_json::Value = serde_json::from_str(node_file).unwrap();
    assert_eq!(node["model"], "patched");
    assert_eq!(shown["authoredFiles"].as_object().unwrap().len(), 2);

    let (ok, out, err) = definition("history", &[]);
    assert!(ok, "{out}{err}");

    let (ok, out, err) = definition("export", &["--to", "preview", "--dry-run"]);
    assert!(ok, "{out}{err}");
    assert!(!root.join("preview").exists());
    let patch = r#"[{"op":"add","path":"/workflow.json/description","value":"edited"}]"#;
    let (ok, out, err) = definition("update", &["--patch", patch, "--dry-run"]);
    assert!(ok, "{out}{err}");

    let (ok, out, err) = definition("export", &["--to", "exported"]);
    assert!(ok, "{out}{err}");
    assert_eq!(
        fs::read_to_string(root.join("exported/workflow.json")).unwrap(),
        declaration
    );
    assert_eq!(
        fs::read_to_string(root.join("exported/nodes/worker.json")).unwrap(),
        node_file
    );
    assert_eq!(fs::read_dir(root.join("exported")).unwrap().count(), 2);

    let (ok, out, err) = definition("update-prompt", &["--text", "new prompt"]);
    assert!(
        !ok && err.contains("a derived workflow's prompts are edited in its parent"),
        "{out}{err}"
    );
}

#[test]
fn derived_workflow_registration_rejects_removed_mutable_flag_and_missing_parent() {
    let env = IsolatedNokoEnv::new();
    write(
        &env.root().join("source/workflow.json"),
        &json!({"workflowId":"derived", "extends":{"workflowId":"base"}}),
    );
    let removed = env
        .command()
        .args(["workflow", "register", "source", "--mutable"])
        .output()
        .unwrap();
    assert_eq!(removed.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&removed.stderr).contains("mutable"));

    let missing_parent = env
        .command()
        .args(["workflow", "register", "source"])
        .output()
        .unwrap();
    let err = String::from_utf8_lossy(&missing_parent.stderr);
    assert!(
        !missing_parent.status.success() && err.contains("base"),
        "{err}"
    );
}
