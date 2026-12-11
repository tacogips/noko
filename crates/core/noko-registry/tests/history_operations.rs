use noko_fsafe::Root;
use noko_registry::wfhistory::{
    chunks::sha256,
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::{bundle_digest, inventory},
    snapshots::SnapshotStore,
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn history_operations_pagination_and_restore() {
    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    fs::set_permissions(&scope, fs::Permissions::from_mode(0o700)).unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir_all(ownership.join("nested")).unwrap();
    fs::write(
        ownership.join("workflow.json"),
        r#"{"scriptPath":"nested/run"}"#,
    )
    .unwrap();
    fs::write(ownership.join("nested/run"), b"script").unwrap();
    fs::set_permissions(
        ownership.join("nested/run"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    let path = ownership.to_str().unwrap().to_owned();
    let identity = BundleIdentity {
        workflow_id: "demo".into(),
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
    let inventory = inventory(
        identity.clone(),
        &Root::open(&ownership, true, None).unwrap(),
    )
    .unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    assert!(store.list_bundles(&identity, 10, None).unwrap().is_empty());
    assert!(!history.join("snapshots").exists());
    let time = chrono::DateTime::parse_from_rfc3339("2025-01-01T00:00:00Z")
        .unwrap()
        .to_utc();
    for id in ["a", "c", "b"] {
        store.publish_bundle(id, &inventory, time).unwrap();
    }
    let ids = |cursor| {
        store
            .list_bundles(&identity, 2, cursor)
            .unwrap()
            .into_iter()
            .map(|m| m.snapshot_id)
            .collect::<Vec<_>>()
    };
    assert_eq!(ids(None), ["c", "b"]);
    assert_eq!(ids(Some("b")), ["a"]);
    assert!(store.list_bundles(&identity, 0, None).is_err());
    assert!(store.list_bundles(&identity, 1001, None).is_err());
    assert!(store.list_bundles(&identity, 1, Some("missing")).is_err());
    store
        .publish_bundle("later", &inventory, time + chrono::Duration::seconds(1))
        .unwrap();
    assert_eq!(ids(None), ["later", "c"]);
    store.publish_bundle("virtual", &inventory, time).unwrap();
    let (mut manifest, _) = store.read_bundle("virtual", &identity).unwrap();
    let mut virtual_file = manifest.files[0].clone();
    virtual_file.relative_path = ".noko-shared-nodes/external/file".into();
    manifest.files.push(virtual_file.clone());
    virtual_file.relative_path = ".riela-shared-nodes/external/file".into();
    manifest.files.push(virtual_file);
    manifest
        .files
        .sort_by(|a, b| a.relative_path.cmp(&b.relative_path));
    manifest.bundle_digest = bundle_digest(&manifest.target, &manifest.files).unwrap();
    // Match the production canonical (key-sorted) manifest encoding.
    let mut encoded = serde_json::to_value(&manifest).unwrap();
    encoded.sort_all_objects();
    let encoded = serde_json::to_vec(&encoded).unwrap();
    let snapshot = history.join("snapshots/virtual");
    for (name, bytes) in [
        ("manifest.json", encoded.clone()),
        (
            "manifest.sha256",
            format!("{}\n", sha256(&encoded)).into_bytes(),
        ),
    ] {
        let path = snapshot.join(name);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(&path, bytes).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o444)).unwrap();
    }
    let virtual_output = scope.join("virtual-output");
    store
        .restore_bundle("virtual", &identity, &virtual_output)
        .unwrap();
    assert!(!virtual_output.join(".noko-shared-nodes").exists());
    assert!(!virtual_output.join(".riela-shared-nodes").exists());
    let output = scope.join("restored");
    store.restore_bundle("a", &identity, &output).unwrap();
    assert_eq!(fs::read(output.join("nested/run")).unwrap(), b"script");
    assert_eq!(
        fs::metadata(output.join("nested/run"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o755
    );
    assert!(store.restore_bundle("a", &identity, &output).is_err());
    assert_eq!(fs::read(output.join("nested/run")).unwrap(), b"script");
    let link = scope.join("link");
    std::os::unix::fs::symlink(&output, &link).unwrap();
    assert!(store.restore_bundle("a", &identity, &link).is_err());
    let manifest = history.join("snapshots/a/manifest.json");
    fs::set_permissions(&manifest, fs::Permissions::from_mode(0o644)).unwrap();
    fs::write(&manifest, b"corrupt").unwrap();
    fs::set_permissions(&manifest, fs::Permissions::from_mode(0o444)).unwrap();
    assert!(store.list_bundles(&identity, 2, None).is_err());
    assert!(
        store
            .restore_bundle("a", &identity, &scope.join("bad"))
            .is_err()
    );
    assert!(!scope.join("bad").exists());
    assert!(!fs::read_dir(&scope).unwrap().any(|e| {
        e.unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".restore-")
    }));
}
