use super::{ContainerLimits, OciRunError, blocked};
use crate::{ContainerError, ContainerRuntime, HostPaths, ResolvedContainer, SandboxError};
use noko_fsafe::Identity;
use noko_procrun::{ProcessRunner, RunResult};
use std::{path::PathBuf, time::SystemTime};
use tokio_util::sync::CancellationToken;

/// A locally resolved content-addressed OCI image identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolImage(String);
impl ToolImage {
    /// Parse an exact lower-case SHA-256 image identifier.
    pub fn parse(value: &str) -> Result<Self, ContainerError> {
        let valid = value.strip_prefix("sha256:").is_some_and(|hex| {
            hex.len() == 64
                && hex
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        });
        if !valid {
            return Err(ContainerError::InvalidTarget("tool image digest"));
        }
        Ok(Self(value.to_owned()))
    }
    /// Return the normalized identifier.
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Host-resolved image and resource limits for a tool container.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
#[derive(Clone)]
pub struct ToolContainerProfile {
    pub(crate) resolved: ResolvedContainer,
    pub(crate) image: ToolImage,
    pub(crate) limits: ContainerLimits,
    pub(crate) docker_host: Option<String>,
    pub(crate) cgroup_manager: Option<crate::CgroupManager>,
    pub(crate) apple_admission: Option<std::sync::Arc<super::AppleContainerAdmission>>,
}
impl std::fmt::Debug for ToolContainerProfile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ToolContainerProfile")
            .field("resolved", &self.resolved)
            .field("image", &self.image)
            .field("limits", &self.limits)
            .field("docker_host", &self.docker_host)
            .field("apple_admitted", &self.apple_admission.is_some())
            .finish()
    }
}
impl ToolContainerProfile {
    #[cfg(any(target_os = "linux", all(test, unix)))]
    pub(super) fn add_cgroup_manager(&self, args: &mut Vec<String>) -> Result<(), SandboxError> {
        if let Some(manager) = self.cgroup_manager {
            if self.runtime() != ContainerRuntime::Podman {
                return Err(blocked("cgroup manager requires podman"));
            }
            let value = match manager {
                crate::CgroupManager::Systemd => "systemd",
                crate::CgroupManager::Cgroupfs => "cgroupfs",
                crate::CgroupManager::Auto => {
                    return Err(blocked("automatic cgroup manager was not resolved"));
                }
            };
            args.insert(0, format!("--cgroup-manager={value}"));
        }
        Ok(())
    }
    /// Override the selected Podman cgroup manager.
    pub fn with_cgroup_manager(
        mut self,
        manager: Option<crate::CgroupManager>,
    ) -> Result<Self, SandboxError> {
        if manager.is_some() && self.runtime() != ContainerRuntime::Podman {
            return Err(blocked("cgroup manager requires podman"));
        }
        self.cgroup_manager = manager;
        Ok(self)
    }

    /// Whether the host must resolve automatic cgroup selection.
    pub fn needs_cgroup_session_detection(&self) -> bool {
        self.cgroup_manager == Some(crate::CgroupManager::Auto)
    }

    /// Resolve automatic selection using the host composition root's session check.
    pub fn with_systemd_user_session(mut self, available: bool) -> Self {
        if self.cgroup_manager == Some(crate::CgroupManager::Auto) {
            self.cgroup_manager = Some(if available {
                crate::CgroupManager::Systemd
            } else {
                crate::CgroupManager::Cgroupfs
            });
        }
        self
    }

    /// Whether verified Apple Container admission is bound to this profile.
    pub fn is_apple_admitted(&self) -> bool {
        self.apple_admission.is_some()
    }

    /// The selected container runtime.
    pub fn runtime(&self) -> ContainerRuntime {
        self.resolved.runtime()
    }
    /// The approved runtime executable.
    pub fn runner_path(&self) -> &std::path::Path {
        self.resolved.runner_path()
    }
    /// The immutable image identity.
    pub fn image(&self) -> &ToolImage {
        &self.image
    }
    /// Resource ceilings for this profile.
    pub fn limits(&self) -> ContainerLimits {
        self.limits
    }

    /// The explicitly selected local Docker endpoint, if configured.
    pub fn docker_host(&self) -> Option<&str> {
        self.docker_host.as_deref()
    }

    /// Set the explicitly configured local Docker endpoint.
    pub fn with_docker_host(mut self, endpoint: Option<String>) -> Result<Self, SandboxError> {
        if let Some(value) = &endpoint {
            let path = value
                .strip_prefix("unix://")
                .ok_or_else(|| blocked("Docker endpoint must be a local Unix socket"))?;
            if !std::path::Path::new(path).is_absolute()
                || path.contains(char::is_whitespace)
                || path.contains('\0')
            {
                return Err(blocked("Docker endpoint must be a local Unix socket"));
            }
        }
        self.docker_host = if self.runtime() == ContainerRuntime::Docker {
            endpoint
        } else {
            None
        };
        Ok(self)
    }

    /// Validate the runtime, image and limits before admitting tool execution.
    pub fn new(resolved: ResolvedContainer, limits: ContainerLimits) -> Result<Self, SandboxError> {
        if resolved.runtime() == ContainerRuntime::AppleContainer {
            return Err(blocked(
                "Apple Container requires verified workload isolation and shutdown",
            ));
        }
        limits.validate()?;
        let image = ToolImage::parse(resolved.image())
            .map_err(|_| blocked("tool image must be an exact SHA-256 image ID"))?;
        let cgroup_manager = resolved.cgroup_manager;
        Ok(Self {
            resolved,
            image,
            limits,
            docker_host: None,
            cgroup_manager,
            apple_admission: None,
        })
    }

    /// Bind the verified Apple CLI and durable custody to an Apple tool profile.
    pub fn new_with_apple_admission(
        resolved: ResolvedContainer,
        limits: ContainerLimits,
        admission: std::sync::Arc<super::AppleContainerAdmission>,
    ) -> Result<Self, SandboxError> {
        if resolved.runtime() != ContainerRuntime::AppleContainer
            || resolved.runner_path().canonicalize().ok().as_deref() != Some(admission.cli_path())
        {
            return Err(blocked("Apple Container profile does not match admission"));
        }
        limits.validate()?;
        let image = ToolImage::parse(resolved.image())
            .map_err(|_| blocked("tool image must be an exact SHA-256 image ID"))?;
        let cgroup_manager = resolved.cgroup_manager;
        Ok(Self {
            resolved,
            image,
            limits,
            docker_host: None,
            cgroup_manager,
            apple_admission: Some(admission),
        })
    }
}

/// A bounded tool invocation; no caller environment, stdin or descriptors are accepted.
#[derive(Debug)]
pub struct ToolInvocation {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub read_only_files: Vec<((PathBuf, Identity), PathBuf)>,
    pub stdout_limit: u64,
    pub stderr_limit: u64,
    pub deadline: SystemTime,
}
impl ToolInvocation {
    #[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
    pub(super) fn validate(&self) -> Result<(), SandboxError> {
        if !self.program.is_absolute()
            || self.program.to_str().is_none()
            || self
                .program
                .components()
                .any(|c| c == std::path::Component::ParentDir)
        {
            return Err(blocked("OCI executable must be an absolute guest path"));
        }
        if !(1..=4).contains(&self.read_only_files.len()) {
            return Err(blocked("tool requires one to four read-only directories"));
        }
        let mut destinations = std::collections::HashSet::new();
        for ((source, _), destination) in &self.read_only_files {
            let safe_mount_path = |path: &std::path::Path| {
                path.to_str().is_some_and(|text| {
                    !text
                        .chars()
                        .any(|c| matches!(c, ',' | '=' | '"') || c.is_control())
                })
            };
            if !safe_mount_path(source)
                || !safe_mount_path(destination)
                || !source.is_absolute()
                || source
                    .components()
                    .any(|c| c == std::path::Component::ParentDir)
                || !destination.starts_with("/input")
                || destination == std::path::Path::new("/input")
                || destination
                    .components()
                    .any(|c| c == std::path::Component::ParentDir)
                || !super::command::valid_destination(destination)
                || destination == &self.program
                || !destinations.insert(destination)
            {
                return Err(blocked("invalid tool directory source or destination"));
            }
        }
        Ok(())
    }
}

/// Execute an isolated, locally available tool image.
pub async fn run_tool_container(
    profile: &ToolContainerProfile,
    host: &HostPaths,
    invocation: ToolInvocation,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    #[cfg(target_os = "linux")]
    {
        invocation.validate()?;
        super::linux::run_tool(profile, host, invocation, runner, cancel).await
    }
    #[cfg(target_os = "macos")]
    {
        invocation.validate()?;
        super::apple::tool::run(profile, host, invocation, runner, cancel).await
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (profile, host, invocation, runner, cancel);
        Err(blocked("verified OCI bind mounts require a native Linux runtime").into())
    }
}

/// Inspect the local image and verify its immutable digest before admission.
pub async fn inspect_tool_container(
    profile: &ToolContainerProfile,
    host: &HostPaths,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    deadline: SystemTime,
) -> Result<String, OciRunError> {
    #[cfg(target_os = "linux")]
    {
        super::linux::inspect_tool(profile, host, runner, cancel, deadline).await
    }
    #[cfg(target_os = "macos")]
    {
        let _ = host;
        super::apple::tool::inspect(profile, runner, cancel, deadline).await
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (profile, host, runner, cancel, deadline);
        Err(blocked("verified OCI bind mounts require a native Linux runtime").into())
    }
}
