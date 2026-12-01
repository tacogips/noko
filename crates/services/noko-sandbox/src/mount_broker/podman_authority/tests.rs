use super::*;

fn identity() -> PodmanEngineIdentity {
    PodmanEngineIdentity {
        version: "5.4.2".into(),
        api_version: "5.4.2".into(),
        runtime_name: "runc".into(),
        runtime_path: "/usr/bin/runc".into(),
        runtime_version: "1.1.15+ds1".into(),
        oci_spec_version: "1.2.0".into(),
        cgroup_manager: "cgroupfs".into(),
    }
}
#[test]
#[ignore = "requires root-owned protected paths under /run"]
fn exited_cleanup_requires_exact_persisted_proof() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir_in("/run").unwrap();
    let graph = dir.path().join("graph");
    let run = dir.path().join("run");
    let id = FullContainerId::new("a".repeat(64)).unwrap();
    let layer = "b".repeat(64);
    let rootfs = graph.join("vfs/dir").join(&layer);
    let bundle = graph.join("vfs-containers").join(id.as_str());
    let static_dir = bundle.join("userdata");
    let run_state = run.join("vfs-containers").join(id.as_str());
    for path in [&rootfs, &static_dir, &run_state] {
        std::fs::create_dir_all(path).unwrap();
    }
    let storage = PodmanStorageAuthority::open(
        graph.clone(),
        run.clone(),
        "vfs".into(),
        identity(),
        EngineGeneration::new("fixture").unwrap(),
    )
    .unwrap();
    let mounted = serde_json::json!({id.as_str(): rootfs});
    let witness = storage.acquire_paths(&id, &mounted).unwrap();
    let record = storage.cleanup_paths(&id, &witness).unwrap();
    let info = serde_json::json!({
        "store": {"graphRoot": graph, "runRoot": run, "graphDriverName": "vfs"},
        "version": {"Version": "5.4.2", "APIVersion": "5.4.2"},
        "host": {"security": {"rootless": false}, "cgroupManager": "cgroupfs",
            "ociRuntime": {"name": "runc", "path": "/usr/bin/runc",
                "version": "runc version 1.1.15+ds1\nspec: 1.2.0"}}
    });
    let native = serde_json::json!({"Id": id.as_str(), "State": {"Status": "exited", "Running": false},
        "StaticDir": static_dir, "OCIConfigPath": static_dir.join("config.json")});
    let bytes = serde_json::to_vec(&serde_json::json!({"root": {"path": rootfs}})).unwrap();
    std::fs::write(static_dir.join("config.json"), &bytes).unwrap();
    let digest: String = Sha256::digest(&bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let empty = serde_json::json!({});
    let prove = |record: &PodmanCleanupPaths,
                 mounts: &serde_json::Value,
                 inspect: &serde_json::Value,
                 hash: &str| {
        storage.revalidate_exited_cleanup(&id, record, &info, mounts, inspect, hash)
    };
    assert!(prove(&record, &empty, &native, &digest).is_ok());
    assert!(prove(&record, &empty, &native, &"0".repeat(64)).is_err());
    assert!(prove(&record, &mounted, &native, &digest).is_err());
    assert!(
        prove(
            &record,
            &serde_json::json!({"other": rootfs}),
            &native,
            &digest
        )
        .is_err()
    );
    assert!(prove(&record, &serde_json::json!([]), &native, &digest).is_err());
    for (field, value) in [
        ("Status", serde_json::json!("initialized")),
        ("Running", serde_json::json!(true)),
    ] {
        let mut changed = native.clone();
        changed["State"][field] = value;
        assert!(prove(&record, &empty, &changed, &digest).is_err());
    }
    let mut changed = native.clone();
    changed["StaticDir"] = serde_json::json!("/wrong");
    assert!(prove(&record, &empty, &changed, &digest).is_err());
    for index in 0..3 {
        let mut changed: PodmanCleanupPaths =
            serde_json::from_value(serde_json::to_value(&record).unwrap()).unwrap();
        changed.identities[index].1 ^= 1;
        assert!(prove(&changed, &empty, &native, &digest).is_err());
    }
    let wrong = serde_json::to_vec(&serde_json::json!({"root": {"path": "/wrong"}})).unwrap();
    std::fs::write(static_dir.join("config.json"), &wrong).unwrap();
    let wrong_digest: String = Sha256::digest(&wrong)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    assert!(prove(&record, &empty, &native, &wrong_digest).is_err());
}

#[test]
fn unmounted_inventory_rejects_exact_id_and_canonical_conflicts() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("root");
    let other = dir.path().join("other");
    let alias = dir.path().join("alias");
    std::fs::create_dir(&root).unwrap();
    std::fs::create_dir(&other).unwrap();
    symlink(&root, &alias).unwrap();
    let id = FullContainerId::new("a".repeat(64)).unwrap();
    let valid = serde_json::json!({"other": other});
    assert!(ensure_unmounted_without_conflict(valid.as_object().unwrap(), &id, &root).is_ok());
    for invalid in [
        serde_json::json!({id.as_str(): root}),
        serde_json::json!({"other": alias}),
        serde_json::json!({"other": null}),
        serde_json::json!({"other": dir.path().join("missing")}),
    ] {
        assert!(
            ensure_unmounted_without_conflict(invalid.as_object().unwrap(), &id, &root).is_err()
        );
    }
}

#[test]
fn mounted_rootfs_requires_exact_unique_id_and_vfs_leaf() {
    let id = FullContainerId::new("a".repeat(64)).unwrap();
    let other = "b".repeat(64);
    let path = format!("/store/vfs/dir/{}", "c".repeat(64));
    let graph = Path::new("/store");
    assert_eq!(
        mounted_rootfs(graph, &id, &serde_json::json!({id.as_str(): path})).unwrap(),
        PathBuf::from(&path)
    );
    assert!(mounted_rootfs(graph, &id, &serde_json::json!({other.as_str(): path})).is_err());
    assert!(
        mounted_rootfs(
            graph,
            &id,
            &serde_json::json!({id.as_str(): path, other.as_str(): path})
        )
        .is_err()
    );
    for invalid in [
        "/store/vfs/dir/../escape",
        "/store/vfs/dir/abc",
        "/elsewhere/vfs/dir/abc",
    ] {
        assert!(mounted_rootfs(graph, &id, &serde_json::json!({id.as_str(): invalid})).is_err());
    }
}

#[test]
fn cleanup_record_round_trips_without_path_fields() {
    let record = PodmanCleanupPaths {
        container_id: "a".repeat(64),
        vfs_layer: "b".repeat(64),
        graph_identity: (1, 2),
        run_identity: (3, 4),
        identities: [(5, 6), (7, 8), (9, 10)],
    };
    let mut value = serde_json::to_value(&record).unwrap();
    let restored: PodmanCleanupPaths = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(restored.vfs_layer, record.vfs_layer);
    assert_eq!(restored.identities, record.identities);
    value["path"] = serde_json::json!("/arbitrary");
    assert!(serde_json::from_value::<PodmanCleanupPaths>(value).is_err());
}

#[test]
fn rejects_untrusted_store_configuration() {
    let generation = EngineGeneration::new("host-1").unwrap();
    for driver in ["", "../vfs", "VFS", "vfs/other"] {
        assert!(
            PodmanStorageAuthority::open(
                PathBuf::from("/not-a-store"),
                PathBuf::from("/not-a-run"),
                driver.into(),
                identity(),
                generation.clone()
            )
            .is_err()
        );
    }
    assert!(
        PodmanStorageAuthority::open(
            PathBuf::from("relative"),
            PathBuf::from("/not-a-run"),
            "vfs".into(),
            identity(),
            generation.clone()
        )
        .is_err()
    );
    assert!(
        PodmanStorageAuthority::open(
            PathBuf::from("/same"),
            PathBuf::from("/same"),
            "vfs".into(),
            identity(),
            generation
        )
        .is_err()
    );
}

#[test]
fn created_index_requires_unique_full_id_and_layer_mappings() {
    let id = FullContainerId::new("a".repeat(64)).unwrap();
    let layer = "b".repeat(64);
    let other = "c".repeat(64);
    let parse =
        |value: serde_json::Value| created_index_layer(&serde_json::to_vec(&value).unwrap(), &id);
    assert_eq!(
        parse(serde_json::json!([{"id": id.as_str(), "layer": layer, "names": []}])).unwrap(),
        layer
    );
    for value in [
        serde_json::json!({"id": id.as_str(), "layer": layer}),
        serde_json::json!([{"id": id.as_str()}]),
        serde_json::json!([{"id": id.as_str(), "layer": null}]),
        serde_json::json!([{"id": id.as_str(), "layer": "short"}]),
        serde_json::json!([{"id": other, "layer": layer}]),
        serde_json::json!([{"id": id.as_str(), "layer": layer}, {"id": id.as_str(), "layer": other}]),
        serde_json::json!([{"id": id.as_str(), "layer": layer}, {"id": other, "layer": layer}]),
    ] {
        assert!(parse(value).is_err());
    }
    let duplicate = format!(
        r#"[{{"id":"{}","id":"{}","layer":"{}"}}]"#,
        id.as_str(),
        id.as_str(),
        layer
    );
    assert!(created_index_layer(duplicate.as_bytes(), &id).is_err());
}
