#![forbid(unsafe_code)]

use super::*;
use crate::mount_broker::{EngineGeneration, HostStageProvision, OwnedStageBinding};

#[test]
fn provision_binds_owner_root_and_descriptor_and_retains_charge() {
    let temp = tempfile::tempdir().unwrap();
    let journal = temp.path().join("journal");
    let stage = temp.path().join("stage");
    let wrong = temp.path().join("wrong");
    fs::create_dir(&journal).unwrap();
    fs::create_dir(&stage).unwrap();
    fs::create_dir(&wrong).unwrap();
    let custody = fixture(&journal, 2);
    let mut lease = test_lease(&custody, &stage);
    lease.authority.root = MountStageRoot::test_pin_synthetic(&stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let peer = (123, 123, 42);
    let source = lease.request.entries[0].2.try_clone().unwrap();
    let source_stamp = stamp(&source).unwrap();
    let root = lease.authority.root.clone();
    let attempt = lease.authority.reservation.attempt.clone();
    let grant = Grant {
        synthetic_paths: Some(vec![stage]),
        stages: vec![],
        bindings: vec![(7, Rights::ReadOnly, source_stamp)],
        authority: lease.authority,
        peer_uid: peer.0,
        peer_gid: peer.1,
        peer_pid: peer.2,
    };
    let generation = EngineGeneration::new("synthetic").unwrap();
    let other = EngineGeneration::new("different").unwrap();
    grant.prepare_engine_intent(&generation).unwrap();
    grant.prepare_engine_intent(&generation).unwrap();
    assert!(grant.prepare_engine_intent(&other).is_err());
    let binding = OwnedStageBinding {
        slot: 7,
        rights: Rights::ReadOnly,
        source,
    };
    let provision = HostStageProvision::new(grant, root.clone(), vec![binding], peer);
    assert!(provision.validate().is_ok());
    let (grant, _, bindings) = provision.into_parts();
    let provision = HostStageProvision::new(grant, root.clone(), bindings, (124, 123, 42));
    assert!(provision.validate().is_err());
    let (grant, _, bindings) = provision.into_parts();
    let provision = HostStageProvision::new(
        grant,
        MountStageRoot::test_pin_synthetic(&wrong),
        bindings,
        peer,
    );
    assert!(provision.validate().is_err());
    let (grant, _, mut bindings) = provision.into_parts();
    bindings[0].source = openat2(
        CWD,
        wrong.as_path(),
        OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )
    .unwrap();
    let provision = HostStageProvision::new(grant, root, bindings, peer);
    assert!(provision.validate().is_err());
    drop(provision);
    assert!(journal.join(format!("lease-{attempt}")).exists());
    assert_eq!(custody.journal.validate_records().unwrap().len(), 2);
}

#[test]
fn native_grant_rejects_mismatched_authority_and_retains_failed_provision() {
    use crate::mount_broker::{HostEngineConfig, HostNativeGrant};
    use crate::{
        ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
        DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
        SandboxPolicy, WorkflowContainer, validate_sandbox_policy,
    };
    use noko_procrun::CommandSpec;
    use std::collections::HashMap;

    let temp = tempfile::tempdir().unwrap();
    let journal = temp.path().join("journal");
    let stage = temp.path().join("stage");
    let app = temp.path().join("app");
    let owner = temp.path().join("owner");
    for dir in [&journal, &stage, &app, &owner] {
        fs::create_dir(dir).unwrap();
    }
    for dir in ["home", "tmp"] {
        fs::create_dir(stage.join(dir)).unwrap();
    }
    let custody = fixture(&journal, 2);
    let mut lease = test_lease(&custody, &stage);
    lease.authority.root = MountStageRoot::test_pin_synthetic(&stage);
    lease.authority.root_stamp = lease.authority.root.authority().unwrap();
    let source = lease.request.entries[0].2.try_clone().unwrap();
    let root = lease.authority.root.clone();
    let peer = (123, 123, 42);
    let grant = Grant {
        synthetic_paths: Some(vec![stage.clone()]),
        stages: vec![],
        bindings: vec![(7, Rights::Writable, stamp(&source).unwrap())],
        authority: lease.authority,
        peer_uid: peer.0,
        peer_gid: peer.1,
        peer_pid: peer.2,
    };
    let provision = HostStageProvision::new(
        grant,
        root,
        vec![OwnedStageBinding {
            slot: 7,
            rights: Rights::Writable,
            source,
        }],
        peer,
    );
    let host = HostPaths {
        app_root: app,
        owner_home: owner,
        state_dir: stage.clone(),
    };
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: stage,
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::new(),
    };
    let approved = validate_sandbox_policy(&policy, &host).unwrap();
    let image = format!("sha256:{}", "a".repeat(64));
    let other_image = format!("sha256:{}", "b".repeat(64));
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            "/usr/bin/docker".into(),
            [image.clone(), other_image.clone()],
        )
        .unwrap();
    let resolve = |image: &str| {
        let registry = ContainerRegistry::parse_toml(&format!("[profiles.default-local]\nruntime='docker'\nimage='{image}'\nrunnerPath='/usr/bin/docker'\n")).unwrap();
        let env = DefaultContainerOverrides {
            profile: Some("default-local".into()),
            ..Default::default()
        };
        let spec: noko_workflow::instance::sandbox::Sandbox =
            serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
        match registry
            .resolve_workflow_sandbox(&spec, &env, &inventory)
            .unwrap()
            .unwrap()
        {
            WorkflowContainer::Resolved(target) => target,
            _ => panic!("expected resolved target"),
        }
    };
    let target = resolve(&image);
    let engine = Arc::new(
        HostEngineConfig::new(
            temp.path().join("engine.sock"),
            123,
            123,
            EngineGeneration::new("one").unwrap(),
        )
        .unwrap(),
    );
    let mut command = CommandSpec::new("/fixture");
    command.inherit_env = false;
    command.stdin = Some(b"approved".to_vec());
    let limits = ContainerLimits::default();
    let bound = HostNativeGrant::new(
        provision,
        target.clone(),
        engine.clone(),
        &command,
        &approved,
        limits,
    )
    .unwrap();
    assert!(
        bound
            .validate_request(&target, &engine, &command, &approved, limits)
            .is_ok()
    );
    assert!(
        bound
            .validate_request(&resolve(&other_image), &engine, &command, &approved, limits)
            .is_err()
    );
    let other_engine = Arc::new(
        HostEngineConfig::new(
            temp.path().join("engine.sock"),
            123,
            123,
            EngineGeneration::new("one").unwrap(),
        )
        .unwrap(),
    );
    assert!(
        bound
            .validate_request(&target, &other_engine, &command, &approved, limits)
            .is_err()
    );
    command.stdin = Some(b"changed".to_vec());
    assert!(
        bound
            .validate_request(&target, &engine, &command, &approved, limits)
            .is_err()
    );
    command.stdin = Some(b"approved".to_vec());
    let mut changed_limits = limits;
    changed_limits.pids += 1;
    assert!(
        bound
            .validate_request(&target, &engine, &command, &approved, changed_limits)
            .is_err()
    );
    let provision = bound.into_provision();
    command.stdin = Some(vec![0; crate::MAX_STDIO_INPUT as usize + 1]);
    let failure = match HostNativeGrant::new(provision, target, engine, &command, &approved, limits)
    {
        Ok(_) => panic!("oversized stdin accepted"),
        Err(failure) => failure,
    };
    assert!(failure.provision.validate().is_ok());
}
