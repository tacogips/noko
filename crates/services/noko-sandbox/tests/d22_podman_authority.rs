#![cfg(target_os = "linux")]

use noko_sandbox::mount_broker::{
    EngineGeneration, FullContainerId, HostEngineConfig, PodmanEngineIdentity,
    PodmanStorageAuthority,
};
use serde_json::Value;
use std::{fs, path::PathBuf};

#[test]
#[ignore = "requires the isolated privileged Podman 5.4.2 engine fixture"]
fn real_podman_initialized_storage_authority() {
    let env = |name: &str| std::env::var(name).expect(name);
    let read_json =
        |name: &str| -> Value { serde_json::from_slice(&fs::read(env(name)).unwrap()).unwrap() };
    let generation = EngineGeneration::new("podman-authority-fixture").unwrap();
    let storage = PodmanStorageAuthority::open(
        PathBuf::from(env("NOKO_D22_PODMAN_GRAPH_ROOT")),
        PathBuf::from(env("NOKO_D22_PODMAN_RUN_ROOT")),
        "vfs".into(),
        PodmanEngineIdentity {
            version: "5.4.2".into(),
            api_version: "5.4.2".into(),
            runtime_name: "runc".into(),
            runtime_path: "/usr/bin/runc".into(),
            runtime_version: "1.1.15+ds1".into(),
            oci_spec_version: "1.2.0".into(),
            cgroup_manager: "cgroupfs".into(),
        },
        generation.clone(),
    )
    .unwrap();
    let engine = HostEngineConfig::new(
        PathBuf::from(env("NOKO_D22_ENGINE_SOCKET")),
        0,
        0,
        generation,
    )
    .unwrap()
    .with_podman_storage(storage)
    .unwrap();
    engine.connect().expect("authenticate engine socket");
    let storage = engine.podman_storage().expect("bound storage");
    let id = FullContainerId::new(env("NOKO_D22_PODMAN_CONTAINER_ID")).unwrap();
    let created = read_json("NOKO_D22_PODMAN_CREATED_INSPECT");
    assert!(storage.read_initialized_spec(&id, &created).is_err());

    let initialized = read_json("NOKO_D22_PODMAN_INITIALIZED_INSPECT");
    let bytes = storage
        .read_initialized_spec(&id, &initialized)
        .expect("read exact initialized bundle");
    let specification: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(specification["process"]["user"]["uid"], 65534);
    assert_eq!(specification["process"]["noNewPrivileges"], true);
    let mut wrong_dir = initialized;
    wrong_dir["StaticDir"] = serde_json::json!("/run/unrelated");
    assert!(storage.read_initialized_spec(&id, &wrong_dir).is_err());

    let info = read_json("NOKO_D22_PODMAN_INFO");
    storage
        .verify_engine_info(&info)
        .expect("verify actual libpod info against the trusted fixture identity");
    for report in [
        "runc version 1.1.14\nspec: 1.2.0",
        "runc version 1.1.15+ds1\nspec: 1.0.2",
        "runc version 1.1.15+ds1\nspec: 1.2.0\nspec: 1.2.0",
    ] {
        let mut changed = info.clone();
        changed["host"]["ociRuntime"]["version"] = report.into();
        assert!(storage.verify_engine_info(&changed).is_err());
    }
}
