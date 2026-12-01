use super::{TrustedPodmanPaths, verify_constraints};
use crate::mount_broker::{
    Custody, DockerEngine, EngineGeneration, FullContainerId, HostEngineConfig, LostCreateOutcome,
    PodmanEngineIdentity, PodmanStorageAuthority,
    custody::{
        CreateMount, CreateSpec, Workload, cold_test_intent, write_native_lost_create_request,
    },
};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

fn env(name: &str) -> String {
    std::env::var(name).expect(name)
}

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

fn engine_config(graph_root: &Path, run_root: &Path) -> HostEngineConfig {
    let generation = EngineGeneration::new("podman-effective-fixture").unwrap();
    HostEngineConfig::new(
        PathBuf::from(env("NOKO_D22_ENGINE_SOCKET")),
        0,
        0,
        generation.clone(),
    )
    .unwrap()
    .with_podman_storage(
        PodmanStorageAuthority::open(
            graph_root.to_owned(),
            run_root.to_owned(),
            "vfs".into(),
            identity(),
            generation,
        )
        .unwrap(),
    )
    .unwrap()
}

#[test]
#[ignore = "requires the isolated Podman fixture with a named, labeled created container"]
fn real_podman_lost_create_recovers_exact_container() {
    recover_lost_created_container(false);
}

#[test]
#[ignore = "requires the isolated Podman fixture with a named, labeled created container"]
fn real_podman_lost_create_resumes_before_cold_receipt() {
    recover_lost_created_container(true);
}

fn recover_lost_created_container(id_recorded: bool) {
    let graph_root = PathBuf::from(env("NOKO_D22_PODMAN_GRAPH_ROOT"));
    let run_root = PathBuf::from(env("NOKO_D22_PODMAN_RUN_ROOT"));
    let fixture_root = graph_root.parent().unwrap();
    let config = engine_config(&graph_root, &run_root);
    let id = FullContainerId::new(env("NOKO_D22_PODMAN_CONTAINER_ID")).unwrap();
    let attempt = format!("noko-oci-{}", "a".repeat(32));
    let nonce = "b".repeat(32);
    let journal = tempfile::tempdir_in(fixture_root).unwrap();
    fs::set_permissions(journal.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let custody = Custody::open(journal.path(), 2).unwrap();
    let spec = CreateSpec {
        image: env("NOKO_D22_PODMAN_IMAGE"),
        user: "65534:65534".into(),
        mounts: vec![CreateMount {
            source: fixture_root.join("stage").to_str().unwrap().to_owned(),
            target: fixture_root.join("source").to_str().unwrap().to_owned(),
            read_only: false,
        }],
        workload: None,
    };
    write_native_lost_create_request(
        &custody,
        config.generation(),
        &attempt,
        &nonce,
        spec,
        id_recorded.then_some(&id),
    );
    drop(custody);
    let mut reopened = Custody::open(journal.path(), 2).unwrap();
    if id_recorded {
        reopened
            .reconcile_engine_removal(&attempt, &config)
            .unwrap();
    } else {
        assert_eq!(
            reopened.reconcile_lost_create(&attempt, &config).unwrap(),
            LostCreateOutcome::Adopted(id.clone())
        );
    }
    reopened
        .reconcile_engine_removal(&attempt, &config)
        .unwrap();
    let read = |kind| -> Value {
        serde_json::from_slice(&fs::read(journal.path().join(format!("{kind}-{attempt}"))).unwrap())
            .unwrap()
    };
    assert_eq!(read("absent")["container"], id.as_str());
    assert_eq!(read("cold")["container"], id.as_str());
    for kind in ["init", "start", "released"] {
        assert!(!journal.path().join(format!("{kind}-{attempt}")).exists());
    }
}

#[test]
#[ignore = "requires an isolated privileged Podman 5.4.2 fixture"]
fn real_created_bundle_has_exact_cleanup_paths() {
    let graph_root = PathBuf::from(env("NOKO_D22_PODMAN_GRAPH_ROOT"));
    let run_root = PathBuf::from(env("NOKO_D22_PODMAN_RUN_ROOT"));
    let config = engine_config(&graph_root, &run_root);
    let engine = DockerEngine::connect(&config).unwrap();
    let id = FullContainerId::new(env("NOKO_D22_PODMAN_CONTAINER_ID")).unwrap();
    let fetch = |path: &str| -> Value {
        let (code, body) = engine.request("GET", path, None).unwrap();
        assert_eq!(code, 200);
        serde_json::from_slice(&body).unwrap()
    };
    let info = fetch("/v4.0.0/libpod/info");
    let native = fetch(&format!("/v4.0.0/libpod/containers/{}/json", id.as_str()));
    let mut compatibility = engine.inspect_exact(&id).unwrap().unwrap();
    let mounted = fetch("/v4.0.0/libpod/containers/showmounted");
    let storage = config.podman_storage().unwrap();
    let record = storage
        .acquire_created_cleanup_paths(&id, &info, &native, &compatibility, &mounted)
        .unwrap();
    let serialized = serde_json::to_value(&record).unwrap();
    assert_eq!(serialized["container_id"], id.as_str());
    assert_eq!(serialized["identities"].as_array().unwrap().len(), 3);
    compatibility["State"]["Running"] = json!(true);
    assert!(
        storage
            .acquire_created_cleanup_paths(&id, &info, &native, &compatibility, &mounted)
            .is_err()
    );
    let root = graph_root.parent().unwrap();
    let journal = tempfile::tempdir_in(root).unwrap();
    fs::set_permissions(journal.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let stage = tempfile::tempdir_in(root).unwrap();
    let custody = Custody::open(journal.path(), 2).unwrap();
    let intent = cold_test_intent(
        &custody,
        stage.path(),
        config.generation(),
        &id,
        compatibility["Image"].as_str().unwrap(),
    );
    intent
        .record_podman_cold_cleanup(&id, config.generation(), || Ok(record))
        .unwrap();
    let attempt = intent.attempt().to_owned();
    assert!(!journal.path().join(format!("init-{attempt}")).exists());
    drop(intent);
    drop(custody);
    let mut reopened = Custody::open(journal.path(), 2).unwrap();
    reopened
        .reconcile_engine_removal(&attempt, &config)
        .unwrap();
    let absence = journal.path().join(format!("absent-{attempt}"));
    let recorded: Value = serde_json::from_slice(&fs::read(absence).unwrap()).unwrap();
    assert_eq!(recorded["container"], id.as_str());
    assert!(!journal.path().join(format!("released-{attempt}")).exists());
    reopened
        .reconcile_engine_removal(&attempt, &config)
        .unwrap();
}

#[test]
#[ignore = "requires an isolated privileged Podman 5.4.2 fixture"]
fn real_initialized_bundle_matches_effective_policy() {
    let read_json =
        |name: &str| -> Value { serde_json::from_slice(&fs::read(env(name)).unwrap()).unwrap() };
    let graph_root = PathBuf::from(env("NOKO_D22_PODMAN_GRAPH_ROOT"));
    let run_root = PathBuf::from(env("NOKO_D22_PODMAN_RUN_ROOT"));
    let engine = engine_config(&graph_root, &run_root);
    engine.connect().expect("authenticate engine socket");
    let storage = engine.podman_storage().unwrap();
    storage
        .verify_engine_info(&read_json("NOKO_D22_PODMAN_INFO"))
        .unwrap();
    let id = FullContainerId::new(env("NOKO_D22_PODMAN_CONTAINER_ID")).unwrap();
    let inspect = read_json("NOKO_D22_PODMAN_INITIALIZED_INSPECT");
    let mounted = read_json("NOKO_D22_PODMAN_MOUNTED");
    let rootfs = PathBuf::from(mounted[id.as_str()].as_str().unwrap());
    let spec_bytes = storage.read_initialized_spec(&id, &inspect).unwrap();
    let observed: Value = serde_json::from_slice(&spec_bytes).unwrap();

    let directory = graph_root.parent().unwrap().to_str().unwrap();
    let source = format!("{directory}/source");
    let spec = CreateSpec {
        image: env("NOKO_D22_PODMAN_IMAGE"),
        user: "65534:65534".into(),
        mounts: vec![CreateMount {
            source: format!("{directory}/stage"),
            target: source.clone(),
            read_only: false,
        }],
        workload: Some(Workload {
            argv: vec!["/fixture".into(), format!("{directory}/synthetic-sentinel")],
            env: vec![
                format!("HOME={source}/home"),
                format!("TEMP={source}/tmp"),
                format!("TMP={source}/tmp"),
                format!("TMPDIR={source}/tmp"),
            ],
            working_dir: source,
            memory_mib: 512,
            cpus: 1,
            pids: 128,
            stdin_len: Some(0),
            stdin: Some(Vec::new()),
        }),
    };
    let trusted_paths = TrustedPodmanPaths {
        graph_root: &graph_root,
        run_root: &run_root,
        rootfs: &rootfs,
        image_path: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    };
    assert!(
        verify_constraints(&spec, id.as_str(), &trusted_paths, &identity(), &observed),
        "the exact initialized OCI bundle must match the admitted workload"
    );
    let mut tampered = observed;
    tampered["process"]["capabilities"]["bounding"] = json!(["CAP_SYS_ADMIN"]);
    assert!(!verify_constraints(
        &spec,
        id.as_str(),
        &trusted_paths,
        &identity(),
        &tampered
    ));
}
