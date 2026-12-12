#![forbid(unsafe_code)]

use noko_sandbox::{
    ContainerError, ContainerInventory, ContainerRegistry, ContainerRegistryStore,
    ContainerRuntime, ContainerSelection, ContainerTarget, DefaultContainerOverrides,
    DefaultSelection, REGISTRY_FILE,
};
const MAX_PROFILES: usize = 256;
use tempfile::TempDir;

fn store() -> (TempDir, ContainerRegistryStore) {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = dir.path().canonicalize().unwrap();
    let store = ContainerRegistryStore::open(&path).unwrap();
    (dir, store)
}
fn add(
    store: &mut ContainerRegistryStore,
    name: &str,
    replace: bool,
) -> Result<(), ContainerError> {
    store.register(
        name,
        ContainerRuntime::Podman,
        "image:v1".into(),
        None,
        replace,
    )
}
#[test]
fn register_list_show_roundtrip() {
    let (dir, mut store) = store();
    add(&mut store, "work", false).unwrap();
    assert_eq!(store.list(), vec![store.show("work").unwrap()]);
    assert_eq!(
        ContainerRegistryStore::open(&dir.path().canonicalize().unwrap())
            .unwrap()
            .list(),
        store.list()
    );
}
#[test]
fn register_duplicate_requires_replace() {
    let (dir, mut store) = store();
    add(&mut store, "work", false).unwrap();
    assert!(add(&mut store, "work", false).is_err());
    store
        .register(
            "work",
            ContainerRuntime::Docker,
            "image:v2".into(),
            Some("/opt/new-runner".into()),
            true,
        )
        .unwrap();
    let reopened = ContainerRegistryStore::open(&dir.path().canonicalize().unwrap()).unwrap();
    let profile = reopened.show("work").unwrap();
    assert_eq!(profile.runtime, ContainerRuntime::Docker);
    assert_eq!(profile.image, "image:v2");
    assert_eq!(
        profile.runner_path.as_deref(),
        Some(std::path::Path::new("/opt/new-runner"))
    );
}
#[test]
fn remove_default_requires_force() {
    let (_dir, mut store) = store();
    add(&mut store, "work", false).unwrap();
    store
        .set_default(DefaultSelection::Profile("work".into()))
        .unwrap();
    assert!(store.remove("work", false).is_err());
    store.remove("work", true).unwrap();
    assert!(store.default_view().is_none());
    assert!(store.list().is_empty());
}
#[test]
fn set_default_profile_and_runtime() {
    let (_dir, mut store) = store();
    add(&mut store, "work", false).unwrap();
    store
        .set_default(DefaultSelection::Profile("work".into()))
        .unwrap();
    assert!(store.show("work").unwrap().is_default);
    let runtime = DefaultSelection::Runtime {
        runtime: ContainerRuntime::Docker,
        image: "image:v1".into(),
        runner_path: None,
    };
    store.set_default(runtime.clone()).unwrap();
    assert_eq!(store.default_view(), Some(runtime));
    store.clear_default().unwrap();
    assert_eq!(store.default_view(), None);
}
#[test]
fn written_file_parses_with_reader() {
    let (dir, mut store) = store();
    store
        .register(
            "work",
            ContainerRuntime::Podman,
            "image:v1".into(),
            Some("/opt/runner".into()),
            false,
        )
        .unwrap();
    store
        .set_default(DefaultSelection::Profile("work".into()))
        .unwrap();
    let text = std::fs::read_to_string(dir.path().join(REGISTRY_FILE)).unwrap();
    assert!(text.contains("runnerPath"));
    let parsed = ContainerRegistry::parse_toml(&text).unwrap();
    let loaded = ContainerRegistry::load(&dir.path().canonicalize().unwrap()).unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Podman,
            "/opt/runner".into(),
            ["image:v1".into()],
        )
        .unwrap();
    for registry in [parsed, loaded] {
        let resolved = registry
            .resolve(
                &ContainerSelection::Default,
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        assert_eq!(resolved.runner_path(), std::path::Path::new("/opt/runner"));
        assert_eq!(resolved.image(), "image:v1");
        assert_eq!(resolved.runtime(), ContainerRuntime::Podman);
    }
}
#[test]
fn rejects_invalid_name_image_runner_path() {
    let (_dir, mut store) = store();
    for name in [
        "",
        "default",
        "auto",
        "docker",
        "podman",
        "apple-container",
        "Upper",
        "-bad",
        "a_b",
        &"a".repeat(64),
    ] {
        assert!(add(&mut store, name, false).is_err());
    }
    for image in ["", "a b", "a\nb", &"a".repeat(513)] {
        assert!(
            store
                .register("work", ContainerRuntime::Podman, image.into(), None, false)
                .is_err()
        );
    }
    for path in ["relative", "/opt/../runner"] {
        assert!(
            store
                .register(
                    "work",
                    ContainerRuntime::Podman,
                    "image".into(),
                    Some(path.into()),
                    false
                )
                .is_err()
        );
    }
}
#[test]
fn profile_cap_enforced() {
    let (_dir, mut store) = store();
    for i in 0..MAX_PROFILES {
        add(&mut store, &format!("profile-{i}"), false).unwrap();
    }
    assert!(add(&mut store, "overflow", false).is_err());
    assert_eq!(store.list().len(), MAX_PROFILES);
}
#[cfg(unix)]
#[test]
fn rejects_symlinked_registry_file() {
    let (dir, mut store) = store();
    let target = dir.path().join("target");
    std::fs::write(&target, "sentinel").unwrap();
    std::os::unix::fs::symlink(&target, dir.path().join(REGISTRY_FILE)).unwrap();
    assert!(add(&mut store, "work", false).is_err());
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "sentinel");
    assert!(
        std::fs::symlink_metadata(dir.path().join(REGISTRY_FILE))
            .unwrap()
            .file_type()
            .is_symlink()
    );
}

#[tokio::test]
async fn apple_registration_still_resolves_blocked() {
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
    use noko_sandbox::{
        ContainerLimits, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
        SandboxPolicy, WorkflowContainer, run_workflow_container,
    };
    use std::{future::Future, pin::Pin};
    use tokio_util::sync::CancellationToken;
    struct NoSpawn;
    impl ProcessRunner for NoSpawn {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            panic!("unbound Apple runtime must not spawn")
        }
    }
    let (dir, mut store) = store();
    store
        .register(
            "mac",
            ContainerRuntime::AppleContainer,
            "image:v1".into(),
            Some("/opt/container".into()),
            false,
        )
        .unwrap();
    assert_eq!(
        store.show("mac").unwrap().runtime,
        ContainerRuntime::AppleContainer
    );
    let registry = ContainerRegistry::load(&dir.path().canonicalize().unwrap()).unwrap();
    let selection = ContainerSelection::Concrete(ContainerTarget::Profile {
        name: "mac".into(),
        image: None,
        runner_path: None,
    });
    assert!(matches!(
        registry.resolve(
            &selection,
            &DefaultContainerOverrides::default(),
            &ContainerInventory::default()
        ),
        Err(ContainerError::RuntimeUnavailable)
    ));
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            "/opt/container".into(),
            ["image:v1".into()],
        )
        .unwrap();
    let resolved = registry
        .resolve(
            &selection,
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap();
    assert_eq!(resolved.runtime(), ContainerRuntime::AppleContainer);
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: dir.path().into(),
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: Default::default(),
    };
    let host = HostPaths {
        app_root: dir.path().into(),
        owner_home: dir.path().into(),
        state_dir: dir.path().into(),
    };
    let error = run_workflow_container(
        &WorkflowContainer::Resolved(resolved),
        &policy,
        &host,
        ContainerLimits::default(),
        CommandSpec::new("/bin/true"),
        &NoSpawn,
        CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    #[cfg(unix)]
    assert!(
        error
            .to_string()
            .contains("Apple Container is not admitted on this host")
    );
}

#[test]
fn reader_rejects_unknown_registration_fields() {
    assert!(
        ContainerRegistry::parse_toml(
            "[profiles.work]\nruntime = 'podman'\nimage = 'image'\nunknown = true\n"
        )
        .is_err()
    );
}
