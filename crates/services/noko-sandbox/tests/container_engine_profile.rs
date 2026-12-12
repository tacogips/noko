#![forbid(unsafe_code)]

use noko_sandbox::{
    CgroupManager, ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    ContainerSelection, ContainerTarget, DefaultContainerOverrides, ToolContainerProfile,
};
use std::path::PathBuf;

#[test]
fn engine_profile_cgroup_validation() {
    for manager in ["systemd", "cgroupfs", "auto"] {
        let config = format!(
            "[profiles.media]\nruntime = 'podman'\nimage = 'sha256:{}'\ncgroupManager = '{manager}'\n",
            "a".repeat(64)
        );
        assert!(ContainerRegistry::parse_toml(&config).is_ok());
    }
    for config in [
        "[profiles.media]\nruntime = 'docker'\nimage = 'image'\ncgroupManager = 'cgroupfs'\n",
        "[profiles.media]\nruntime = 'podman'\nimage = 'image'\ncgroupManager = 'invalid'\n",
        "[profiles.media]\nruntime = 'podman'\nimage = 'image'\nunknown = true\n",
    ] {
        assert!(ContainerRegistry::parse_toml(config).is_err());
    }
}

#[test]
fn engine_profile_docker_rejects_cgroup_override() {
    let image = format!("sha256:{}", "a".repeat(64));
    let path = PathBuf::from("/usr/bin/docker");
    let mut inventory = ContainerInventory::default();
    inventory
        .register(ContainerRuntime::Docker, path.clone(), [image.clone()])
        .unwrap();
    let resolved = ContainerRegistry::default()
        .resolve(
            &ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime: ContainerRuntime::Docker,
                image: Some(image),
                runner_path: Some(path),
            }),
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap();
    assert!(
        ToolContainerProfile::new(resolved, ContainerLimits::default())
            .unwrap()
            .with_cgroup_manager(Some(CgroupManager::Cgroupfs))
            .is_err()
    );
}
