#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};

use noko_sandbox::{
    ContainerError, ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection,
    ContainerTarget, DefaultContainerOverrides,
};

const MAC: &str = "/opt/fixture/container";
const PODMAN: &str = "/opt/fixture/podman";
const CUSTOM_PODMAN: &str = "/opt/fixture/custom-podman";
const DOCKER: &str = "/opt/fixture/docker";
const BASE: &str = "example.test/test:v1";
const OVERRIDE: &str = "example.test/test:v2";

const REGISTERED: &str = r#"
default = "daily"

[profiles.daily]
runtime = "podman"
image = "example.test/test:v1"
runnerPath = "/opt/fixture/custom-podman"

[profiles.mac]
runtime = "apple-container"
image = "example.test/test:v1"
"#;

fn env(entries: &[(&str, &str)]) -> DefaultContainerOverrides {
    let mut overrides = DefaultContainerOverrides::default();
    for (key, value) in entries {
        match *key {
            "profile" => overrides.profile = Some((*value).to_owned()),
            "runtime" => overrides.runtime = Some((*value).to_owned()),
            "image" => overrides.image = Some((*value).to_owned()),
            _ => {}
        }
    }
    overrides
}

fn inventory() -> ContainerInventory {
    let mut inventory = ContainerInventory::default();
    for (runtime, executable, images) in [
        (ContainerRuntime::AppleContainer, MAC, vec![BASE]),
        (ContainerRuntime::Podman, PODMAN, vec![OVERRIDE]),
        (
            ContainerRuntime::Podman,
            CUSTOM_PODMAN,
            vec![BASE, OVERRIDE],
        ),
        (ContainerRuntime::Docker, DOCKER, vec![BASE]),
    ] {
        inventory
            .register(
                runtime,
                executable.into(),
                images.into_iter().map(str::to_owned),
            )
            .unwrap();
    }
    inventory
        .set_preferred_runner(ContainerRuntime::Podman, Path::new(PODMAN))
        .unwrap();
    inventory
}

#[test]
fn registered_default_differs_by_environment() {
    let inventory = inventory();
    let a = ContainerRegistry::parse_toml(REGISTERED).unwrap();
    let b = ContainerRegistry::parse_toml(
        "[default]\nruntime = \"apple-container\"\nimage = \"example.test/test:v1\"",
    )
    .unwrap();
    for (registry, runtime, path) in [
        (a, ContainerRuntime::Podman, CUSTOM_PODMAN),
        (b, ContainerRuntime::AppleContainer, MAC),
    ] {
        let selection = registry
            .resolve(
                &ContainerSelection::Default,
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        assert_eq!(selection.runtime(), runtime);
        assert_eq!(selection.runner_path(), Path::new(path));
        assert_eq!(selection.image(), BASE);
    }
}

#[test]
fn host_override_precedence_is_deterministic() {
    let registry = ContainerRegistry::parse_toml(REGISTERED).unwrap();
    let inventory = inventory();
    for (entries, runtime, runner, image) in [
        (
            vec![("profile", "mac")],
            ContainerRuntime::AppleContainer,
            MAC,
            BASE,
        ),
        (
            vec![("runtime", "podman"), ("image", OVERRIDE)],
            ContainerRuntime::Podman,
            CUSTOM_PODMAN,
            OVERRIDE,
        ),
        (
            vec![("profile", "mac"), ("runtime", "apple-container")],
            ContainerRuntime::AppleContainer,
            MAC,
            BASE,
        ),
        (
            vec![("runtime", "docker"), ("image", BASE)],
            ContainerRuntime::Docker,
            DOCKER,
            BASE,
        ),
        (
            vec![("image", OVERRIDE)],
            ContainerRuntime::Podman,
            CUSTOM_PODMAN,
            OVERRIDE,
        ),
    ] {
        let resolved = registry
            .resolve(&ContainerSelection::Default, &env(&entries), &inventory)
            .unwrap();
        assert_eq!(resolved.runtime(), runtime);
        assert_eq!(resolved.runner_path(), Path::new(runner));
        assert_eq!(resolved.image(), image);
    }
    let missing_profile = env(&[
        ("profile", "unregistered"),
        ("runtime", "docker"),
        ("image", BASE),
    ]);
    assert!(matches!(
        registry.resolve(&ContainerSelection::Default, &missing_profile, &inventory),
        Err(ContainerError::ProfileUnavailable)
    ));
    let runtime_only = [("runtime", "docker")];
    let invalid_image = [("image", " ")];
    let conflicting = [("profile", "mac"), ("runtime", "docker")];
    for invalid in [runtime_only.as_slice(), &invalid_image, &conflicting] {
        assert!(matches!(
            registry.resolve(&ContainerSelection::Default, &env(invalid), &inventory),
            Err(ContainerError::InvalidDefaultEnvironment(_))
        ));
    }
}

#[test]
fn invalid_default_runtime_overrides_fail_closed() {
    let registry = ContainerRegistry::parse_toml(REGISTERED).unwrap();
    let inventory = inventory();
    for runtime in ["", "unknown"] {
        let overrides = DefaultContainerOverrides {
            runtime: Some(runtime.to_owned()),
            ..Default::default()
        };
        assert!(matches!(
            registry.resolve(&ContainerSelection::Default, &overrides, &inventory),
            Err(ContainerError::InvalidDefaultEnvironment(_))
        ));
    }
}

#[test]
fn explicit_targets_are_independent_of_host_default_overrides() {
    let inventory = inventory();
    let registry = ContainerRegistry::parse_toml(REGISTERED).unwrap();
    let invalid_env = env(&[
        ("runtime", "unknown"),
        ("profile", "unavailable"),
        ("image", "invalid image"),
    ]);
    let runtime = ContainerSelection::Concrete(ContainerTarget::Runtime {
        runtime: ContainerRuntime::Podman,
        image: None,
        runner_path: None,
    });
    let resolved = registry
        .resolve(&runtime, &invalid_env, &inventory)
        .unwrap();
    assert_eq!(resolved.runner_path(), Path::new(PODMAN));
    assert_eq!(resolved.image(), OVERRIDE);

    let profile = ContainerSelection::Concrete(ContainerTarget::Profile {
        name: "daily".into(),
        image: Some(OVERRIDE.into()),
        runner_path: Some(PODMAN.into()),
    });
    let resolved = registry
        .resolve(&profile, &invalid_env, &inventory)
        .unwrap();
    assert_eq!(resolved.runner_path(), Path::new(PODMAN));
    assert_eq!(resolved.image(), OVERRIDE);

    let missing = ContainerSelection::Concrete(ContainerTarget::Profile {
        name: "missing".into(),
        image: None,
        runner_path: None,
    });
    assert!(matches!(
        registry.resolve(&missing, &invalid_env, &inventory),
        Err(ContainerError::ProfileUnavailable)
    ));
}

#[test]
fn missing_or_incomplete_default_never_infers_available_runtime() {
    let registry = ContainerRegistry::default();
    let inventory = inventory();
    for entries in [env(&[("runtime", "docker")]), env(&[("image", BASE)])] {
        assert!(matches!(
            registry.resolve(&ContainerSelection::Default, &entries, &inventory),
            Err(ContainerError::InvalidDefaultEnvironment(_))
        ));
    }
    let unrelated_inputs = env(&[
        ("PATH", "/opt/fixture"),
        ("NOKO_CONTAINER_RUNTIME", "docker"),
    ]);
    assert!(matches!(
        registry.resolve(&ContainerSelection::Default, &unrelated_inputs, &inventory),
        Err(ContainerError::DefaultUnavailable)
    ));
    let usable = env(&[("runtime", "docker"), ("image", BASE)]);
    assert_eq!(
        registry
            .resolve(&ContainerSelection::Default, &usable, &inventory)
            .unwrap()
            .runtime(),
        ContainerRuntime::Docker
    );
}

#[test]
fn unavailable_or_ambiguous_runtime_runner_and_image_fail_without_fallback() {
    let registry = ContainerRegistry::parse_toml(REGISTERED).unwrap();
    let target = |runtime, runner_path, image| {
        ContainerSelection::Concrete(ContainerTarget::Runtime {
            runtime,
            runner_path,
            image,
        })
    };
    let runtime = ContainerRuntime::Podman;
    assert!(matches!(
        registry.resolve(
            &ContainerSelection::Default,
            &DefaultContainerOverrides::default(),
            &ContainerInventory::default()
        ),
        Err(ContainerError::RuntimeUnavailable)
    ));
    let inventory = inventory();
    for path in ["/opt/fixture/unapproved", DOCKER] {
        assert!(matches!(
            registry.resolve(
                &target(runtime, Some(path.into()), Some(BASE.into())),
                &DefaultContainerOverrides::default(),
                &inventory
            ),
            Err(ContainerError::RuntimeUnavailable)
        ));
    }
    assert!(matches!(
        registry.resolve(
            &target(runtime, Some(PathBuf::from(PODMAN)), Some(BASE.into())),
            &DefaultContainerOverrides::default(),
            &inventory
        ),
        Err(ContainerError::ImageUnavailable)
    ));
    assert!(matches!(
        registry.resolve(
            &target(runtime, Some(PathBuf::from(CUSTOM_PODMAN)), None),
            &DefaultContainerOverrides::default(),
            &inventory
        ),
        Err(ContainerError::ImageAmbiguous)
    ));
    let mut ambiguous = ContainerInventory::default();
    for path in [PODMAN, CUSTOM_PODMAN] {
        ambiguous
            .register(runtime, path.into(), [BASE.into()])
            .unwrap();
    }
    assert!(matches!(
        registry.resolve(
            &target(runtime, None, Some(BASE.into())),
            &DefaultContainerOverrides::default(),
            &ambiguous
        ),
        Err(ContainerError::RunnerAmbiguous)
    ));
}

#[test]
fn malformed_registry_names_and_unusable_target_strings_fail_at_admission() {
    for invalid in [
        "default = 'missing'",
        "[default]\nruntime = 'auto'\nimage = 'test:v1'",
        "[default]\nruntime = 'docker'\nimage = '--help'",
        "[default]\nruntime = 'docker'\nimage = 'test v1'",
        "[default]\nruntime = 'docker'\nimage = 'test:v1'\nrunnerPath = '/opt/../docker'",
        "[default]\nruntime = 'docker'\nimage = 'test:v1'\nrunner_path = '/opt/docker'",
        "[profiles.docker]\nruntime = 'docker'\nimage = 'test:v1'",
        "[profiles.\"dev space\"]\nruntime = 'docker'\nimage = 'test:v1'",
    ] {
        assert!(matches!(
            ContainerRegistry::parse_toml(invalid),
            Err(ContainerError::InvalidRegistry(_))
        ));
    }
    assert!(matches!(
        ContainerRegistry::parse_toml(&" ".repeat(256 * 1024 + 1)),
        Err(ContainerError::InvalidRegistry("size"))
    ));
    let registry = ContainerRegistry::default();
    for runner_path in ["./docker", "/opt/./docker", "/opt//docker"] {
        let target = ContainerSelection::Concrete(ContainerTarget::Runtime {
            runtime: ContainerRuntime::Docker,
            image: Some(BASE.to_owned()),
            runner_path: Some(runner_path.into()),
        });
        assert!(matches!(
            registry.resolve(&target, &DefaultContainerOverrides::default(), &inventory()),
            Err(ContainerError::InvalidTarget("runner path"))
        ));
    }
}

#[cfg(unix)]
#[test]
fn private_registry_rejects_permissive_or_aliased_files() {
    use std::{
        fs::{self, Permissions},
        os::unix::fs::{PermissionsExt, symlink},
    };

    use noko_sandbox::REGISTRY_FILE;

    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let app = base.join("nokoapp");
    let came_from_disk = |app| {
        ContainerRegistry::load(app).and_then(|registry| {
            registry.resolve(
                &ContainerSelection::Default,
                &DefaultContainerOverrides::default(),
                &inventory(),
            )
        })
    };
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::DefaultUnavailable)
    ));

    fs::create_dir(&app).unwrap();
    fs::set_permissions(&app, Permissions::from_mode(0o700)).unwrap();
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::DefaultUnavailable)
    ));

    let file = app.join(REGISTRY_FILE);
    fs::write(&file, REGISTERED).unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::RegistryRead(_))
    ));
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        came_from_disk(&app).unwrap().runner_path(),
        Path::new(CUSTOM_PODMAN)
    );

    fs::set_permissions(&app, Permissions::from_mode(0o755)).unwrap();
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::RegistryRead(_))
    ));
    fs::set_permissions(&app, Permissions::from_mode(0o700)).unwrap();

    let alias = base.join("root-alias");
    symlink(&app, &alias).unwrap();
    assert!(matches!(
        came_from_disk(&alias),
        Err(ContainerError::RegistryRead(_))
    ));

    let renamed = app.join("renamed");
    fs::rename(&file, &renamed).unwrap();
    fs::hard_link(&renamed, &file).unwrap();
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::RegistryRead(_))
    ));
    fs::remove_file(&file).unwrap();
    symlink(&renamed, &file).unwrap();
    assert!(matches!(
        came_from_disk(&app),
        Err(ContainerError::RegistryRead(_))
    ));
}
