//! Plain `workflow validate` applies the plugin-template schema dependency.
#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;
use serde_json::{Value, json};
use std::{fs, path::Path};

fn validate(root: &Path, schema: Option<Value>) -> (bool, Value) {
    let mut agent = json!({"id":"producer", "kind":"agent"});
    if let Some(schema) = schema {
        agent["jsonSchema"] = schema;
    }
    let workflow = json!({
        "id":"templated",
        "nodes":[agent, {"id":"consumer", "kind":"plugin", "pluginId":"noko/consume",
            "inputs":{"token":"{{ input.token }}"}}],
        "transitions":[{"fromStepId":"producer",
            "target":{"kind":"local", "toStepId":"consumer"}}]
    });
    fs::write(
        root.join("workflow.json"),
        serde_json::to_vec(&workflow).unwrap(),
    )
    .unwrap();
    let env = config_db::IsolatedNokoEnv::new();
    let output = env
        .command()
        .args([
            "workflow",
            "validate",
            "--file",
            "workflow.json",
            "--output",
            "json",
        ])
        .current_dir(root)
        .output()
        .unwrap();
    let report = serde_json::from_slice(&output.stdout)
        .unwrap_or_else(|_| panic!("{}", String::from_utf8_lossy(&output.stderr)));
    (output.status.success(), report)
}

#[test]
fn plain_validate_requires_the_schema_a_plugin_template_reads() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let (success, report) = validate(&root, None);
    assert!(!success, "{report}");
    assert_eq!(report["valid"], false);
    assert_eq!(report["diagnostics"][0]["code"], "missingSchema");
    assert_eq!(
        report["diagnostics"][0]["message"],
        "agent output referenced by a plugin template must declare a schema"
    );

    let schema = json!({"type":"object", "properties":{"token":{"type":"string"}}});
    let (success, report) = validate(&root, Some(schema));
    assert!(success, "{report}");
}
