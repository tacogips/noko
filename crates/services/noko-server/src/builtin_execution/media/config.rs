#![forbid(unsafe_code)]

//! Operator-owned settings for containerized media tools.
use serde::Deserialize;

/// Resource ceilings and a named, operator-registered container profile.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MediaToolsConfig {
    pub container: String,
    /// Explicit local Docker socket for this media profile.
    #[serde(default)]
    pub docker_host: Option<String>,
    #[serde(default = "memory")]
    pub memory_mib: u32,
    #[serde(default = "cpus")]
    pub cpus: u8,
    #[serde(default = "pids")]
    pub pids: u16,
    #[serde(default = "timeout")]
    pub timeout_seconds: u64,
}
fn memory() -> u32 {
    1024
}
fn cpus() -> u8 {
    2
}
fn pids() -> u16 {
    64
}
fn timeout() -> u64 {
    600
}
impl MediaToolsConfig {
    /// Apply the explicitly configured endpoint to a resolved tool profile.
    pub fn profile(
        &self,
        resolved: noko_sandbox::ResolvedContainer,
    ) -> Result<noko_sandbox::ToolContainerProfile, noko_sandbox::SandboxError> {
        let limits = self
            .limits()
            .map_err(noko_sandbox::SandboxError::PolicyBlocked)?;
        noko_sandbox::ToolContainerProfile::new(resolved, limits)?
            .with_docker_host(self.docker_host.clone())
    }

    /// Construct a tool profile bound to verified Apple Container authority.
    pub fn profile_with_apple_admission(
        &self,
        resolved: noko_sandbox::ResolvedContainer,
        admission: std::sync::Arc<noko_sandbox::AppleContainerAdmission>,
    ) -> Result<noko_sandbox::ToolContainerProfile, noko_sandbox::SandboxError> {
        let limits = self
            .limits()
            .map_err(noko_sandbox::SandboxError::PolicyBlocked)?;
        noko_sandbox::ToolContainerProfile::new_with_apple_admission(resolved, limits, admission)?
            .with_docker_host(self.docker_host.clone())
    }

    /// Reject settings outside the media-specific resource bounds.
    pub fn limits(&self) -> Result<noko_sandbox::ContainerLimits, &'static str> {
        if !(64..=8192).contains(&self.memory_mib)
            || !(1..=8).contains(&self.cpus)
            || !(16..=256).contains(&self.pids)
            || !(1..=3600).contains(&self.timeout_seconds)
        {
            return Err("invalid media tool limits");
        }
        Ok(noko_sandbox::ContainerLimits {
            memory_mib: self.memory_mib,
            cpus: self.cpus,
            pids: self.pids,
            timeout: std::time::Duration::from_secs(self.timeout_seconds),
            ..Default::default()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn media_tools_config_rejects_host_binary_paths() {
        assert!(
            serde_json::from_str::<MediaToolsConfig>(
                r#"{"container":"media","ffmpeg":"/tmp/ffmpeg"}"#
            )
            .is_err()
        );
    }
    #[test]
    fn media_tools_config_requires_concrete_profile_and_image_id() {
        assert!(serde_json::from_str::<MediaToolsConfig>("{}").is_err());
        let c: MediaToolsConfig = serde_json::from_str(r#"{"container":"media"}"#).unwrap();
        assert!(c.limits().is_ok());
        let c: MediaToolsConfig =
            serde_json::from_str(r#"{"container":"media","memoryMib":63}"#).unwrap();
        assert!(c.limits().is_err());
    }
}

#[cfg(test)]
mod registry_tests {
    use super::MediaToolsConfig;
    use noko_sandbox::{
        ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection,
        ContainerTarget, DefaultContainerOverrides, ToolContainerProfile,
    };
    use std::path::PathBuf;
    fn select(name: &str) -> ContainerSelection {
        ContainerSelection::Concrete(ContainerTarget::Profile {
            name: name.into(),
            image: None,
            runner_path: None,
        })
    }
    #[test]
    fn media_tools_config_ignores_default_container_overrides() {
        let image = format!("sha256:{}", "a".repeat(64));
        let other = format!("sha256:{}", "b".repeat(64));
        let registry = ContainerRegistry::parse_toml(&format!(
            "[profiles.media]\nruntime='docker'\nimage='{image}'\nrunnerPath='/usr/bin/docker'\n"
        ))
        .unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::Docker,
                PathBuf::from("/usr/bin/docker"),
                [image.clone(), other.clone()],
            )
            .unwrap();
        let env = DefaultContainerOverrides {
            image: Some(other),
            ..Default::default()
        };
        let resolved = registry
            .resolve(&select("media"), &env, &inventory)
            .unwrap();
        let config: MediaToolsConfig = serde_json::from_str(r#"{"container":"media"}"#).unwrap();
        assert_eq!(
            ToolContainerProfile::new(resolved, config.limits().unwrap())
                .unwrap()
                .image()
                .as_str(),
            image
        );
    }
    #[test]
    fn profile_forwards_docker_host_only_for_docker() {
        let image = format!("sha256:{}", "a".repeat(64));
        let config: MediaToolsConfig =
            serde_json::from_str(r#"{"container":"media","dockerHost":"unix:///tmp/docker.sock"}"#)
                .unwrap();
        for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
            let mut inventory = ContainerInventory::default();
            inventory
                .register(runtime, PathBuf::from("/usr/bin/runtime"), [image.clone()])
                .unwrap();
            let runtime_name = if runtime == ContainerRuntime::Docker {
                "docker"
            } else {
                "podman"
            };
            let registry = ContainerRegistry::parse_toml(&format!("[profiles.media]\nruntime='{runtime_name}'\nimage='{image}'\nrunnerPath='/usr/bin/runtime'\n")).unwrap();
            let resolved = registry
                .resolve(
                    &select("media"),
                    &DefaultContainerOverrides::default(),
                    &inventory,
                )
                .unwrap();
            let profile = config.profile(resolved).unwrap();
            assert_eq!(
                profile.docker_host(),
                if runtime == ContainerRuntime::Docker {
                    Some("unix:///tmp/docker.sock")
                } else {
                    None
                }
            );
        }
    }
    #[test]
    fn media_tools_absent_when_profile_unavailable() {
        assert!(
            ContainerRegistry::default()
                .resolve(
                    &select("missing"),
                    &DefaultContainerOverrides::default(),
                    &ContainerInventory::default()
                )
                .is_err()
        );
    }
    #[test]
    fn media_tools_config_rejects_unpinned_image() {
        let registry = ContainerRegistry::parse_toml("[profiles.media]\nruntime='docker'\nimage='media:latest'\nrunnerPath='/usr/bin/docker'\n").unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::Docker,
                PathBuf::from("/usr/bin/docker"),
                ["media:latest".to_owned()],
            )
            .unwrap();
        let resolved = registry
            .resolve(
                &select("media"),
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        let config: MediaToolsConfig = serde_json::from_str(r#"{"container":"media"}"#).unwrap();
        assert!(ToolContainerProfile::new(resolved, config.limits().unwrap()).is_err());
    }
}
