use noko_fsafe::Root;
use noko_registry::wfhistory::{
    chunks::sha256,
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::inventory,
    snapshots::SnapshotStore,
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn history_bundle_multifile_roundtrip_and_corruption() {
    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir_all(ownership.join("nested")).unwrap();
    fs::write(
        ownership.join("workflow.json"),
        r#"{"nodeFile":"nested/a","scriptPath":"nested/b"}"#,
    )
    .unwrap();
    let data = vec![42u8; 20000];
    fs::write(ownership.join("nested/a"), &data).unwrap();
    fs::write(ownership.join("nested/b"), &data).unwrap();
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
    let root = Root::open(&ownership, true, None).unwrap();
    let inventory = inventory(identity.clone(), &root).unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    let manifest = store
        .publish_bundle("snap", &inventory, chrono::Utc::now())
        .unwrap();
    let (read, files) = store.read_bundle("snap", &identity).unwrap();
    assert_eq!(manifest, read);
    assert_eq!(files.iter().filter(|f| f.bytes == data).count(), 2);
    store
        .publish_bundle("manifest-corrupt", &inventory, chrono::Utc::now())
        .unwrap();
    store
        .publish_bundle("topology-corrupt", &inventory, chrono::Utc::now())
        .unwrap();
    let manifest_path = history.join("snapshots/manifest-corrupt/manifest.json");
    fs::set_permissions(&manifest_path, fs::Permissions::from_mode(0o644)).unwrap();
    fs::write(&manifest_path, b"{}").unwrap();
    fs::set_permissions(&manifest_path, fs::Permissions::from_mode(0o444)).unwrap();
    assert!(store.read_bundle("manifest-corrupt", &identity).is_err());
    let topology = history.join("snapshots/topology-corrupt");
    fs::set_permissions(&topology, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(topology.join("unexpected"), b"extra").unwrap();
    fs::set_permissions(
        topology.join("unexpected"),
        fs::Permissions::from_mode(0o444),
    )
    .unwrap();
    fs::set_permissions(&topology, fs::Permissions::from_mode(0o555)).unwrap();
    assert!(store.read_bundle("topology-corrupt", &identity).is_err());
    let hash = sha256(&data);
    let object = history.join(format!(
        "snapshots/snap/objects/sha256/{}/{hash}",
        &hash[..2]
    ));
    assert!(object.is_file());
    let objects = history.join("snapshots/snap/objects/sha256");
    let count: usize = fs::read_dir(objects)
        .unwrap()
        .map(|d| fs::read_dir(d.unwrap().path()).unwrap().count())
        .sum();
    assert_eq!(count, 2); // workflow definition and one shared content object
    fs::set_permissions(&object, fs::Permissions::from_mode(0o644)).unwrap();
    fs::write(&object, b"corrupt").unwrap();
    fs::set_permissions(&object, fs::Permissions::from_mode(0o444)).unwrap();
    assert!(store.read_bundle("snap", &identity).is_err());
    assert_eq!(fs::read(object).unwrap(), b"corrupt");
    fs::write(ownership.join("nested/a"), b"changed").unwrap();
    assert!(
        store
            .publish_bundle("drift", &inventory, chrono::Utc::now())
            .is_err()
    );
    assert!(!history.join("snapshots/drift").exists());
}

#[test]
fn history_bundle_schema1_raw_objects() {
    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir_all(ownership.join("nested")).unwrap();
    fs::write(
        ownership.join("workflow.json"),
        r#"{"nodeFile":"nested/a"}"#,
    )
    .unwrap();
    fs::write(ownership.join("nested/a"), b"legacy content").unwrap();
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
    for (id, format) in [("omitted", None), ("explicit", Some("raw-objects"))] {
        store
            .publish_bundle(id, &inventory, chrono::Utc::now())
            .unwrap();
        let snapshot = history.join("snapshots").join(id);
        let manifest_path = snapshot.join("manifest.json");
        let mut manifest: serde_json::Value =
            serde_json::from_slice(&fs::read(&manifest_path).unwrap()).unwrap();
        manifest["schemaVersion"] = 1.into();
        if let Some(format) = format {
            manifest["storageFormat"] = format.into();
        } else {
            manifest.as_object_mut().unwrap().remove("storageFormat");
        }
        let encoded = serde_json::to_vec(&manifest).unwrap();
        fs::set_permissions(&manifest_path, fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(&manifest_path, &encoded).unwrap();
        fs::set_permissions(&manifest_path, fs::Permissions::from_mode(0o444)).unwrap();
        let sidecar = snapshot.join("manifest.sha256");
        fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(&sidecar, format!("{}\n", sha256(&encoded))).unwrap();
        fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o444)).unwrap();
        for file in &inventory.files {
            let hash = &file.metadata.content_digest;
            let object = snapshot.join(format!("objects/sha256/{}/{hash}", &hash[..2]));
            fs::set_permissions(&object, fs::Permissions::from_mode(0o644)).unwrap();
            fs::write(&object, &file.bytes).unwrap();
            fs::set_permissions(&object, fs::Permissions::from_mode(0o444)).unwrap();
        }
        let (read, files) = store.read_bundle(id, &identity).unwrap();
        assert_eq!(read.schema_version, 1);
        assert_eq!(files, inventory.files);
        let hash = &inventory.files[0].metadata.content_digest;
        let object = snapshot.join(format!("objects/sha256/{}/{hash}", &hash[..2]));
        fs::set_permissions(&object, fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(&object, b"corrupt").unwrap();
        fs::set_permissions(&object, fs::Permissions::from_mode(0o444)).unwrap();
        assert!(store.read_bundle(id, &identity).is_err());
        assert_eq!(fs::read(object).unwrap(), b"corrupt");
    }
}
