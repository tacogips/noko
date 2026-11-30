use noko_fsafe::Root;
use noko_registry::wfhistory::{
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::{FileMetadata, bundle_digest, inventory},
};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
};

fn identity(path: &std::path::Path) -> BundleIdentity {
    let path = path.to_str().unwrap().to_owned();
    BundleIdentity {
        workflow_id: "demo".into(),
        source_scope: HistoryScope::Project,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: path.clone(),
        ownership_root: path,
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: false,
    }
}

#[test]
fn history_inventory_declared_nested_files_and_unowned_exclusion() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("nodes")).unwrap();
    fs::create_dir_all(dir.path().join("nested")).unwrap();
    fs::write(
        dir.path().join("workflow.json"),
        r#"{"nodeFile":"nodes/a.json","workflowDirectory":"nested"}"#,
    )
    .unwrap();
    fs::write(
        dir.path().join("nodes/a.json"),
        r#"{"promptTemplateFile":"nodes/prompt.txt"}"#,
    )
    .unwrap();
    fs::write(dir.path().join("nodes/prompt.txt"), "hello").unwrap();
    fs::write(
        dir.path().join("nested/workflow.json"),
        r#"{"scriptPath":"run.sh"}"#,
    )
    .unwrap();
    fs::write(dir.path().join("nested/run.sh"), "run").unwrap();
    fs::set_permissions(
        dir.path().join("nested/run.sh"),
        fs::Permissions::from_mode(0o751),
    )
    .unwrap();
    fs::write(dir.path().join("unowned.txt"), "first").unwrap();
    let canonical = dir.path().canonicalize().unwrap();
    let root = Root::open(&canonical, true, None).unwrap();
    let first = inventory(identity(&canonical), &root).unwrap();
    let paths: Vec<_> = first
        .files
        .iter()
        .map(|f| f.metadata.relative_path.as_str())
        .collect();
    assert_eq!(
        paths,
        [
            "nested/run.sh",
            "nested/workflow.json",
            "nodes/a.json",
            "nodes/prompt.txt",
            "workflow.json"
        ]
    );
    assert!(
        first
            .files
            .iter()
            .find(|f| f.metadata.relative_path == "nested/run.sh")
            .unwrap()
            .metadata
            .executable
    );
    assert_eq!(first.unowned_files[0].metadata.relative_path, "unowned.txt");
    fs::write(dir.path().join("unowned.txt"), "changed").unwrap();
    assert_eq!(
        first.bundle_digest,
        inventory(identity(&canonical), &root)
            .unwrap()
            .bundle_digest
    );
}

#[test]
fn history_inventory_rejects_symlink_and_escape() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("workflow.json"),
        r#"{"nodeFile":"../outside"}"#,
    )
    .unwrap();
    let canonical = dir.path().canonicalize().unwrap();
    let root = Root::open(&canonical, true, None).unwrap();
    assert!(inventory(identity(&canonical), &root).is_err());
    fs::write(dir.path().join("workflow.json"), "{}").unwrap();
    symlink("workflow.json", dir.path().join("link")).unwrap();
    assert!(inventory(identity(&canonical), &root).is_err());
}

#[test]
fn history_inventory_rejects_invalid_identity_and_metadata() {
    let mut target = identity(std::path::Path::new("/workflow"));
    let mut file = FileMetadata {
        relative_path: "workflow.json".into(),
        content_digest: "0".repeat(64),
        byte_count: 0,
        artifact_kind: "workflow-definition".into(),
        executable: false,
    };
    assert!(bundle_digest(&target, &[file.clone()]).is_ok());
    target.workflow_id = "../escape".into();
    assert!(bundle_digest(&target, &[file.clone()]).is_err());
    target.workflow_id = "demo".into();
    target.source_kind = HistorySourceKind::InstalledPackage;
    assert!(bundle_digest(&target, &[file.clone()]).is_err());
    target.source_kind = HistorySourceKind::AuthoredWorkflow;
    file.content_digest = "BAD".into();
    assert!(bundle_digest(&target, &[file.clone()]).is_err());
    file.content_digest = "0".repeat(64);
    file.artifact_kind = "unknown".into();
    assert!(bundle_digest(&target, &[file]).is_err());
}

#[test]
fn history_inventory_recapture_detects_source_drift() {
    let dir = tempfile::tempdir().unwrap();
    let canonical = dir.path().canonicalize().unwrap();
    let workflow = canonical.join("workflow.json");
    let script = canonical.join("run.sh");
    fs::write(&workflow, r#"{"scriptPath":"run.sh"}"#).unwrap();
    fs::write(&script, b"first").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o644)).unwrap();
    let root = Root::open(&canonical, true, None).unwrap();
    let captured = inventory(identity(&canonical), &root).unwrap();
    captured.verify_unchanged(&root).unwrap();

    fs::write(&script, b"other").unwrap();
    assert!(captured.verify_unchanged(&root).is_err());
    fs::write(&script, b"first").unwrap();
    captured.verify_unchanged(&root).unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(captured.verify_unchanged(&root).is_err());
    fs::set_permissions(&script, fs::Permissions::from_mode(0o644)).unwrap();
    fs::write(canonical.join("unowned.txt"), b"extra").unwrap();
    assert!(captured.verify_unchanged(&root).is_err());
}
