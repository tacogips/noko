//! `workflow validate` resolves a derived workflow's parent before validating.
use serde_json::json;
use std::{fs, path::Path, process::Command};

fn write(path: &Path, value: &serde_json::Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn validate(home: &Path, reference: &Path) -> (bool, String) {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["workflow", "validate"])
        .arg(reference)
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home)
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
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let derived = root.join("source/derived/workflow.json");
    write(
        &derived,
        &json!({"workflowId":"derived", "extends":{"workflowId":"base",
            "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}}),
    );
    let (valid, text) = validate(&root, &derived);
    assert!(
        !valid && text.contains("extends missing base 'base'"),
        "{text}"
    );

    let base = root.join(".noko/nokoapp/workflows/workflows/base");
    write(
        &base.join("workflow.json"),
        &json!({"workflowId":"base", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}], "entryStepId":"worker"}),
    );
    write(
        &base.join("nodes/worker.json"),
        &json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
    );
    let (valid, text) = validate(&root, &derived);
    assert!(valid, "{text}");

    write(
        &derived,
        &json!({"workflowId":"derived", "extends":{"workflowId":"base", "nodePatch":[]}}),
    );
    let (valid, text) = validate(&root, &derived);
    assert!(!valid && text.contains("/extends/nodePatch"), "{text}");
}

fn noko(home: &Path, args: &[&str]) -> (bool, String, String) {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home)
        .output()
        .unwrap();
    (
        output.status.success(),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

/// A user-scope parent and a derived child under the project workflows.
fn derived_project(root: &Path, worker: serde_json::Value, extends: serde_json::Value) {
    let base = root.join(".noko/nokoapp/workflows/workflows/base");
    write(
        &base.join("workflow.json"),
        &json!({"workflowId":"base", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}], "entryStepId":"worker"}),
    );
    write(&base.join("nodes/worker.json"), &worker);
    write(
        &root.join(".noko/workflows/derived/workflow.json"),
        &json!({"workflowId":"derived", "extends":extends}),
    );
}

#[test]
fn derived_workflow_always_validates_its_transformed_payloads() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let worker = json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt",
        "output":{"nativeStructuredOutput":true, "jsonSchema":{"type":"object"}}});
    derived_project(&root, worker.clone(), json!({"workflowId":"base"}));
    let path = root.join(".noko/workflows/derived/workflow.json");
    // Both a path and a registered name run the same checks.
    for reference in [path.to_str().unwrap(), "derived"] {
        let (valid, out, err) = noko(&root, &["workflow", "validate", reference]);
        assert!(valid, "{reference}: {out}{err}");
    }

    derived_project(
        &root,
        worker,
        json!({"workflowId":"base",
            "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}),
    );
    for reference in [path.to_str().unwrap(), "derived"] {
        let (valid, out, err) = noko(&root, &["workflow", "validate", reference]);
        assert!(
            !valid && err.contains("native structured output requires a codex-agent backend"),
            "{reference}: {out}{err}"
        );
    }

    derived_project(
        &root,
        json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt",
            "notAPayloadField":true}),
        json!({"workflowId":"base"}),
    );
    let (valid, out, err) = noko(&root, &["workflow", "validate", "derived"]);
    assert!(!valid && err.contains("notAPayloadField"), "{out}{err}");
}

#[test]
fn derived_workflow_definition_show_and_export() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    derived_project(
        &root,
        json!({"id":"worker", "executionBackend":"codex-agent", "model":"gpt"}),
        json!({"workflowId":"base", "agentNodePatch":{"model":"patched"}}),
    );
    let declaration =
        fs::read_to_string(root.join(".noko/workflows/derived/workflow.json")).unwrap();
    let definition = |action: &str, extra: &[&str]| {
        let mut args = vec!["workflow", "definition", action, "derived"];
        args.extend_from_slice(extra);
        args.extend_from_slice(&["--output", "json"]);
        noko(&root, &args)
    };

    let (ok, out, err) = definition("show", &[]);
    assert!(ok, "{out}{err}");
    let shown: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!(shown["runtime"]["workflow"]["id"], "derived");
    assert_eq!(
        shown["runtime"]["nodePayloads"]["worker"]["model"],
        "patched"
    );
    assert_eq!(shown["authoredFiles"]["workflow.json"], declaration);
    assert_eq!(shown["authoredFiles"].as_object().unwrap().len(), 1);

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
    assert_eq!(fs::read_dir(root.join("exported")).unwrap().count(), 1);

    let (ok, out, err) = definition("update-prompt", &["--text", "new prompt"]);
    assert!(
        !ok && err.contains("a derived workflow's prompts are edited in its parent"),
        "{out}{err}"
    );
}

#[test]
fn derived_workflow_registration_explains_the_alternatives() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    write(
        &root.join("source/workflow.json"),
        &json!({"workflowId":"derived", "extends":{"workflowId":"base"}}),
    );
    let (ok, out, err) = noko(&root, &["workflow", "register", "source", "--mutable"]);
    assert!(
        !ok && err.contains("derived (object-form extends) workflows cannot be registered")
            && err.contains("--workflow-definition-dir"),
        "{out}{err}"
    );
}
