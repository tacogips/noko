use noko_fsafe::Root;
use noko_registry::wfhistory::{
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::inventory,
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn history_shared_nodes_capture_nested_and_reject_drift_and_cycles() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    for name in ["main", "first", "second"] {
        fs::create_dir(base.join(name)).unwrap();
    }
    fs::write(
        base.join("main/workflow.json"),
        r#"{"nodes":[{"nodeRef":{"workflowId":"first","nodeId":"aa"}}]}"#,
    )
    .unwrap();
    fs::write(base.join("first/workflow.json"), r#"{"nodes":[{"id":"aa","nodeRef":{"workflowId":"second","nodeId":"bb"},"nodeFile":"node.json"}]}"#).unwrap();
    fs::write(base.join("first/node.json"), r#"{"scriptPath":"run.sh"}"#).unwrap();
    fs::write(base.join("first/run.sh"), b"hello").unwrap();
    fs::set_permissions(base.join("first/run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(
        base.join("second/workflow.json"),
        r#"{"nodes":[{"id":"bb"}]}"#,
    )
    .unwrap();
    let workflow = base.join("main");
    let path = workflow.to_str().unwrap().to_owned();
    let target = BundleIdentity {
        workflow_id: "main".into(),
        source_scope: HistoryScope::Project,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: path.clone(),
        ownership_root: path,
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    };
    let root = Root::open(&workflow, true, None).unwrap();
    let captured = inventory(target.clone(), &root).unwrap();
    let paths: Vec<_> = captured
        .files
        .iter()
        .map(|f| f.metadata.relative_path.as_str())
        .collect();
    assert_eq!(
        paths,
        [
            ".noko-shared-nodes/first/node.json",
            ".noko-shared-nodes/first/run.sh",
            ".noko-shared-nodes/first/workflow.json",
            ".noko-shared-nodes/second/workflow.json",
            "workflow.json"
        ]
    );
    assert!(
        captured
            .files
            .iter()
            .find(|f| f.metadata.relative_path.ends_with("run.sh"))
            .unwrap()
            .metadata
            .executable
    );
    captured.verify_unchanged(&root).unwrap();
    fs::write(base.join("first/run.sh"), b"changed").unwrap();
    assert!(captured.verify_unchanged(&root).is_err());
    fs::write(
        base.join("second/workflow.json"),
        r#"{"nodes":[{"id":"bb","nodeRef":{"workflowId":"first","nodeId":"aa"}}]}"#,
    )
    .unwrap();
    assert!(inventory(target, &root).is_err());
}
