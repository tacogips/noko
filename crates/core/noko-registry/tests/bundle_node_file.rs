//! `nodeFile` payloads are confined to the bundle root and fail closed with a
//! diagnostic naming the step, node and file.
#![cfg(unix)]
use noko_registry::bundle::{
    noderef::{NodeRefError, SharedNodeSource},
    resolved::{BundleError, BundleSource, load_bundle},
};
use serde_json::{Value, json};
use std::{os::unix::fs::symlink, path::Path};

struct NoShared;
impl SharedNodeSource for NoShared {
    fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
        Err(NodeRefError::Source("unused".into()))
    }
    fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
        Err(NodeRefError::Source("unused".into()))
    }
}

const PAYLOAD: &str =
    r#"{"nodeType":"agent","executionBackend":"codex-agent","agentSandbox":"read-only"}"#;

fn load(root: &Path, file: &str) -> Result<Value, BundleError> {
    let workflow = json!({"id":"w",
        "nodes":[{"id":"branch","nodeFile":file}],
        "steps":[{"id":"review","nodeId":"branch"}]});
    std::fs::write(root.join("workflow.json"), workflow.to_string()).unwrap();
    let source = BundleSource::direct(root).unwrap();
    load_bundle(source, None, None, 4096, &NoShared, |_| unreachable!())
        .map(|bundle| bundle.node_payloads.into_values().next().unwrap())
}

fn rejected(root: &Path, file: &str, reason: &str) {
    let message = load(root, file).unwrap_err().to_string();
    let expected = format!("nodeFile '{file}' of node 'branch' (step 'review') {reason}");
    assert!(message.starts_with(&expected), "{message}");
    assert!(!message.contains("agentSandbox"), "{message}");
}

#[test]
fn node_file_resolves_inside_the_root_and_refuses_every_escape() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("bundle");
    std::fs::create_dir_all(root.join("nodes")).unwrap();
    std::fs::write(root.join("nodes/branch.json"), PAYLOAD).unwrap();
    std::fs::write(base.join("outside.json"), PAYLOAD).unwrap();
    assert_eq!(
        load(&root, "nodes/branch.json").unwrap()["agentSandbox"],
        "read-only"
    );

    let outside = base.join("outside.json");
    let path_rule = "is not a path inside the bundle root";
    rejected(&root, outside.to_str().unwrap(), path_rule);
    rejected(&root, "../outside.json", path_rule);
    rejected(&root, "nodes/../../outside.json", path_rule);

    symlink(&outside, root.join("nodes/link.json")).unwrap();
    rejected(
        &root,
        "nodes/link.json",
        "is reached through a symbolic link",
    );
    symlink(&base, root.join("away")).unwrap();
    let message = load(&root, "away/outside.json").unwrap_err().to_string();
    assert!(
        message.starts_with("nodeFile 'away/outside.json' of node 'branch' (step 'review') "),
        "{message}"
    );

    rejected(&root, "nodes/absent.json", "is missing");
    rejected(&root, "nodes", "cannot be read");
    std::fs::write(root.join("nodes/text.json"), "agentSandbox").unwrap();
    rejected(&root, "nodes/text.json", "is not a JSON object");
    std::fs::write(root.join("nodes/list.json"), "[]").unwrap();
    rejected(&root, "nodes/list.json", "is not a JSON object");
}
