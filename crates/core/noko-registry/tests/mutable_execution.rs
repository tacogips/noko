#![cfg(unix)]
use noko_registry::mutable::{MutableError, MutableRegistry};
use std::{
    fs,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
};

fn history_home(base: &std::path::Path) -> std::path::PathBuf {
    let home = base.join("history-home");
    fs::create_dir(&home).unwrap();
    home
}

fn snapshot_container(base: &std::path::Path) -> std::path::PathBuf {
    fs::read_dir(base)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("noko-temporary-snapshot-")
        })
        .unwrap()
}

#[test]
fn mutable_deferred_lookup_acquires_catalog_lock_first() {
    use noko_flock::{LockFile, LockMode};

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    let state = registry.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    let file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(state.join("catalog.lock"))
        .unwrap();
    let lock = LockFile::from_file(file);
    assert!(lock.try_lock(LockMode::Exclusive).unwrap());
    let store = MutableRegistry::with_history_home(registry, base.clone(), history_home(&base));
    assert!(matches!(
        store.open_pinned_for_execution("missing", "digest", "revision", &|_| true),
        Err(MutableError::WouldBlock)
    ));
}

#[test]
fn mutable_execution_keeps_revision_and_guards_deferred_open() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("temporary-workflows");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("sample")).unwrap();
    fs::write(registry.join("sample/workflow.json"), r#"{"id":"sample","nodes":[{"id":"run","kind":"command","command":{"executable":"run.sh"}}]}"#).unwrap();
    fs::write(registry.join("sample/run.sh"), "#!/bin/sh\nprintf r1").unwrap();
    fs::set_permissions(
        registry.join("sample/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    fs::write(registry.join("sample/data"), "r1").unwrap();
    let store =
        MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home(&base));
    let first = store.open("sample", &|_| true).unwrap();
    let pin = first.bundle.pinned_execution.as_ref().unwrap();
    let container = snapshot_container(&base);
    let pinned = pin.open_dir("sample").unwrap();
    assert_eq!(pinned.stat_at("").unwrap().info.mode & 0o777, 0o500);
    assert_eq!(pinned.stat_at("run.sh").unwrap().info.mode & 0o777, 0o500);
    assert_eq!(pinned.stat_at("data").unwrap().info.mode & 0o777, 0o400);
    assert_eq!(
        pinned.read_file("run.sh", 1024).unwrap(),
        b"#!/bin/sh\nprintf r1"
    );
    let second = store
        .open_pinned_for_execution(
            &first.origin_id,
            &first.mutable_registry_digest,
            &first.definition_revision,
            &|_| true,
        )
        .unwrap();
    drop(second);
    for (digest, revision) in [
        ("changed", first.definition_revision.as_str()),
        (first.mutable_registry_digest.as_str(), "changed"),
    ] {
        assert!(matches!(
            store.open_pinned_for_execution(&first.origin_id, digest, revision, &|_| true),
            Err(MutableError::RevisionChangedBeforeLaunch)
        ));
    }
    fs::rename(registry.join("sample"), base.join("old-sample")).unwrap();
    fs::create_dir(registry.join("sample")).unwrap();
    fs::write(registry.join("sample/workflow.json"), r#"{"id":"sample"}"#).unwrap();
    fs::write(registry.join("sample/data"), "r2").unwrap();
    assert_eq!(pinned.read_file("data", 1024).unwrap(), b"r1");
    let node = serde_json::to_value(&first.bundle.workflow.nodes[0].kind).unwrap();
    let executable = node["command"]["executable"].as_str().unwrap();
    let output = std::process::Command::new(executable).output().unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"r1");
    assert!(matches!(
        store.open_pinned_for_execution(
            &first.origin_id,
            &first.mutable_registry_digest,
            &first.definition_revision,
            &|_| true
        ),
        Err(MutableError::RevisionChangedBeforeLaunch)
    ));
    drop(first);
    assert!(!container.exists());
    fs::write(
        registry.join(".registry-state/transactions/pending.json"),
        "{}",
    )
    .unwrap();
    assert!(matches!(
        store.open("sample", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
}

#[test]
fn mutable_execution_preserves_active_snapshot_marker() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("sample")).unwrap();
    fs::write(registry.join("sample/workflow.json"), r#"{"id":"sample"}"#).unwrap();
    let store = MutableRegistry::with_history_home(registry, base.clone(), history_home(&base));
    let bundle = store.open("sample", &|_| true).unwrap();
    let container = snapshot_container(&base);
    let root = container.join("root");
    let path = root.join("capture");
    fs::write(root.join(".noko-transaction"), "active").unwrap();
    drop(bundle);
    assert!(path.exists());
    let pinned = noko_fsafe::Root::open(&root, true, None).unwrap();
    pinned.remove_sealed_tree("capture").unwrap();
    pinned.unlink_at(".noko-transaction").unwrap();
    fs::remove_dir_all(container).unwrap();
}

#[test]
fn mutable_execution_inherited_command_uses_originating_layer() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("base")).unwrap();
    fs::create_dir(registry.join("child")).unwrap();
    fs::write(registry.join("base/workflow.json"), r#"{"id":"base","nodes":[{"id":"run","kind":"command","command":{"executable":"run.sh"}}]}"#).unwrap();
    fs::write(
        registry.join("base/run.sh"),
        "#!/bin/sh\nprintf inherited-r1",
    )
    .unwrap();
    fs::set_permissions(
        registry.join("base/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    fs::write(
        registry.join("child/workflow.json"),
        r#"{"id":"child","extends":"base"}"#,
    )
    .unwrap();
    let store =
        MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home(&base));
    let bundle = store.open("child", &|_| true).unwrap();
    let node = serde_json::to_value(&bundle.bundle.workflow.nodes[0].kind).unwrap();
    let executable = node["command"]["executable"].as_str().unwrap();
    let output = std::process::Command::new(executable).output().unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"inherited-r1");
}

#[test]
fn mutable_execution_rejects_shared_command_without_provenance() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("shared")).unwrap();
    fs::create_dir(registry.join("child")).unwrap();
    fs::write(
        registry.join("shared/workflow.json"),
        r#"{"id":"shared","nodes":[{"id":"bb","kind":"command","command":"echo"}]}"#,
    )
    .unwrap();
    fs::write(registry.join("child/workflow.json"), r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"shared","nodeId":"bb"}}]}"#).unwrap();
    let store = MutableRegistry::with_history_home(registry, base.clone(), history_home(&base));
    let activated = std::cell::Cell::new(false);
    let result = store.open("child", &|_| {
        activated.set(true);
        true
    });
    assert!(activated.get());
    assert!(matches!(
        result,
        Err(MutableError::Bundle(
            noko_registry::bundle::resolved::BundleError::InvalidPayload
        ))
    ));
}

#[test]
fn mutable_execution_rejects_unsafe_executable() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry.join("sample")).unwrap();
    let store =
        MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home(&base));
    for executable in ["../escape", "/bin/sh", "missing"] {
        let workflow = serde_json::json!({"id":"sample", "nodes":[{"id":"run", "kind":"command", "command":{"executable":executable}}]});
        fs::write(registry.join("sample/workflow.json"), workflow.to_string()).unwrap();
        assert!(store.open("sample", &|_| true).is_err(), "{executable}");
    }
}

#[test]
fn mutable_execution_loads_a_script_without_the_exec_bit() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir_all(registry.join("sample/scripts")).unwrap();
    fs::write(registry.join("sample/scripts/run.bash"), "#!/bin/sh\n").unwrap();
    fs::set_permissions(
        registry.join("sample/scripts/run.bash"),
        fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    // The container's working directory is not a bundle path.
    let workflow = serde_json::json!({"id":"sample", "nodes":[{"id":"run", "kind":"command", "command":{"scriptPath":"scripts/run.bash"}}, {"id":"box", "kind":"container", "container":{"image":"synthetic", "workingDirectory":"/app"}}]});
    fs::write(registry.join("sample/workflow.json"), workflow.to_string()).unwrap();
    let store =
        MutableRegistry::with_history_home(registry.clone(), base.clone(), history_home(&base));
    assert!(store.open("sample", &|_| true).is_ok());
}
