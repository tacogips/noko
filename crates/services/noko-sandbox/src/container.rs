use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};

use serde::{Deserialize, Serialize};

use crate::GuestSettings;

/// A supported concrete host container runtime.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ContainerRuntime {
    AppleContainer,
    Docker,
    Podman,
}

impl ContainerRuntime {
    pub(crate) fn parse(value: &str) -> Option<Self> {
        match value {
            "apple-container" => Some(Self::AppleContainer),
            "docker" => Some(Self::Docker),
            "podman" => Some(Self::Podman),
            _ => None,
        }
    }
}

/// Select a registered environment default or an explicit container target.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ContainerSelection {
    Default,
    Concrete(ContainerTarget),
}

/// A concrete runtime or a named host profile with optional node overrides.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ContainerTarget {
    Runtime {
        runtime: ContainerRuntime,
        image: Option<String>,
        runner_path: Option<PathBuf>,
    },
    Profile {
        name: String,
        image: Option<String>,
        runner_path: Option<PathBuf>,
    },
}

/// A validated container selection is unavailable or cannot be determined safely.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ContainerError {
    #[error("invalid container registry definition ({0})")]
    InvalidRegistry(&'static str),
    #[error("could not read the private container registry")]
    RegistryRead(#[source] noko_fsafe::FsafeError),
    #[error("invalid container target ({0})")]
    InvalidTarget(&'static str),
    #[error("invalid or incomplete default container environment ({0})")]
    InvalidDefaultEnvironment(&'static str),
    #[error(
        "no default container is configured; register a default profile or set runtime and image"
    )]
    DefaultUnavailable,
    #[error("the selected container profile is unavailable; check the local container registry")]
    ProfileUnavailable,
    #[error(
        "the selected container runtime or runner is unavailable; check the host runtime inventory"
    )]
    RuntimeUnavailable,
    #[error("more than one container runner is available; select a runner explicitly")]
    RunnerAmbiguous,
    #[error("the selected container image is unavailable in the chosen runtime")]
    ImageUnavailable,
    #[error("more than one container image is available; select an image explicitly")]
    ImageAmbiguous,
}

/// Host-approved runner paths and the exact images available through each runner.
///
/// Populate this from the host's runtime discovery. Workflow input may select from
/// this inventory, but it cannot add runner paths or images to it.
#[derive(Debug, Default, Clone)]
pub struct ContainerInventory {
    runtimes: BTreeMap<ContainerRuntime, RuntimeInventory>,
    endpoints: BTreeMap<ContainerRuntime, String>,
    #[cfg(unix)]
    apple_artifacts: BTreeMap<(PathBuf, String), std::sync::Arc<crate::AppleArtifactSet>>,
}

#[derive(Debug, Default, Clone)]
struct RuntimeInventory {
    preferred: Option<PathBuf>,
    runners: BTreeMap<PathBuf, BTreeSet<String>>,
}

impl ContainerInventory {
    /// Add or refresh a trusted runner and its current available images.
    pub fn register(
        &mut self,
        runtime: ContainerRuntime,
        runner_path: PathBuf,
        images: impl IntoIterator<Item = String>,
    ) -> Result<(), ContainerError> {
        if !valid_runner_path(&runner_path) {
            return Err(ContainerError::InvalidTarget("runner path"));
        }
        let images = images
            .into_iter()
            .map(|image| {
                if valid_image(&image) {
                    Ok(image)
                } else {
                    Err(ContainerError::InvalidTarget("image"))
                }
            })
            .collect::<Result<_, _>>()?;
        #[cfg(unix)]
        if runtime == ContainerRuntime::AppleContainer {
            self.apple_artifacts
                .retain(|(runner, _), _| runner != &runner_path);
        }
        self.runtimes
            .entry(runtime)
            .or_default()
            .runners
            .insert(runner_path, images);
        Ok(())
    }

    /// Add one image to a trusted runner, keeping the images it already has.
    pub fn add_image(
        &mut self,
        runtime: ContainerRuntime,
        runner_path: PathBuf,
        image: String,
    ) -> Result<(), ContainerError> {
        let mut images = self
            .runtimes
            .get(&runtime)
            .and_then(|available| available.runners.get(&runner_path))
            .cloned()
            .unwrap_or_default();
        images.insert(image);
        self.register(runtime, runner_path, images)
    }

    /// Record the engine endpoint trusted host composition selected for a
    /// runtime. Every target resolved afterwards carries it.
    pub fn set_endpoint(
        &mut self,
        runtime: ContainerRuntime,
        endpoint: &str,
    ) -> Result<(), ContainerError> {
        if runtime == ContainerRuntime::AppleContainer || !valid_endpoint(endpoint) {
            return Err(ContainerError::InvalidTarget("engine endpoint"));
        }
        self.endpoints.insert(runtime, endpoint.to_owned());
        Ok(())
    }

    /// The selected engine endpoint of a runtime, if composition set one.
    #[must_use]
    pub fn endpoint(&self, runtime: ContainerRuntime) -> Option<&str> {
        self.endpoints.get(&runtime).map(String::as_str)
    }

    /// A target that names only the engine and runner of an image build, for
    /// checks made before the image exists.
    pub fn build_target(
        &self,
        runtime: ContainerRuntime,
        runner_path: &Path,
    ) -> Result<ResolvedContainer, ContainerError> {
        if !valid_runner_path(runner_path) {
            return Err(ContainerError::InvalidTarget("runner path"));
        }
        Ok(ResolvedContainer {
            runtime,
            runner_path: runner_path.to_owned(),
            image: "noko-build:pending".to_owned(),
            endpoint: self.endpoints.get(&runtime).cloned(),
            guest: GuestSettings::default(),
            cgroup_manager: None,
            #[cfg(unix)]
            apple_artifacts: None,
        })
    }

    /// Bind an owner-provisioned artifact set to an already inventoried, pinned Apple image.
    #[cfg(unix)]
    pub fn bind_apple_artifacts(
        &mut self,
        runner: &Path,
        image: &str,
        artifacts: std::sync::Arc<crate::AppleArtifactSet>,
    ) -> Result<(), ContainerError> {
        let digest = image
            .strip_prefix("sha256:")
            .ok_or(ContainerError::InvalidTarget("image must be pinned"))?;
        if digest.len() != 64
            || !digest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(ContainerError::InvalidTarget("image must be pinned"));
        }
        self.resolve(ContainerRuntime::AppleContainer, Some(image), Some(runner))?;
        artifacts
            .verify()
            .map_err(|_| ContainerError::ImageUnavailable)?;
        self.apple_artifacts
            .insert((runner.to_owned(), image.to_owned()), artifacts);
        Ok(())
    }

    /// Select the preferred runner when a runtime has more than one admitted path.
    pub fn set_preferred_runner(
        &mut self,
        runtime: ContainerRuntime,
        runner_path: &Path,
    ) -> Result<(), ContainerError> {
        let available = self
            .runtimes
            .get_mut(&runtime)
            .filter(|available| available.runners.contains_key(runner_path))
            .ok_or(ContainerError::RuntimeUnavailable)?;
        available.preferred = Some(runner_path.to_owned());
        Ok(())
    }

    pub(crate) fn resolve(
        &self,
        runtime: ContainerRuntime,
        image: Option<&str>,
        runner: Option<&Path>,
    ) -> Result<ResolvedContainer, ContainerError> {
        if runner.is_some_and(|path| !valid_runner_path(path)) {
            return Err(ContainerError::InvalidTarget("runner path"));
        }
        if image.is_some_and(|value| !valid_image(value)) {
            return Err(ContainerError::InvalidTarget("image"));
        }
        let available = self
            .runtimes
            .get(&runtime)
            .ok_or(ContainerError::RuntimeUnavailable)?;
        let (runner, images) = match runner.or(available.preferred.as_deref()) {
            Some(path) => available
                .runners
                .get_key_value(path)
                .ok_or(ContainerError::RuntimeUnavailable)?,
            None if available.runners.len() == 1 => available
                .runners
                .first_key_value()
                .ok_or(ContainerError::RuntimeUnavailable)?,
            None => return Err(ContainerError::RunnerAmbiguous),
        };
        let image = match image {
            Some(image) => images.get(image).ok_or(ContainerError::ImageUnavailable)?,
            None if images.len() > 1 => return Err(ContainerError::ImageAmbiguous),
            None => images.first().ok_or(ContainerError::ImageUnavailable)?,
        };
        Ok(ResolvedContainer {
            runtime,
            runner_path: runner.clone(),
            image: image.clone(),
            endpoint: self.endpoints.get(&runtime).cloned(),
            guest: GuestSettings::default(),
            cgroup_manager: None,
            #[cfg(unix)]
            apple_artifacts: self
                .apple_artifacts
                .get(&(runner.clone(), image.clone()))
                .cloned(),
        })
    }
}

/// A concrete runtime, trusted runner path, and required image admitted on the host.
#[derive(Debug, Clone)]
pub struct ResolvedContainer {
    runtime: ContainerRuntime,
    runner_path: PathBuf,
    image: String,
    endpoint: Option<String>,
    guest: GuestSettings,
    pub(crate) cgroup_manager: Option<crate::registry::CgroupManager>,
    #[cfg(unix)]
    apple_artifacts: Option<std::sync::Arc<crate::AppleArtifactSet>>,
}

impl PartialEq for ResolvedContainer {
    fn eq(&self, other: &Self) -> bool {
        let same = self.runtime == other.runtime
            && self.runner_path == other.runner_path
            && self.image == other.image
            && self.endpoint == other.endpoint
            && self.guest == other.guest
            && self.cgroup_manager == other.cgroup_manager;
        #[cfg(unix)]
        {
            same && match (&self.apple_artifacts, &other.apple_artifacts) {
                (Some(a), Some(b)) => std::sync::Arc::ptr_eq(a, b),
                (None, None) => true,
                _ => false,
            }
        }
        #[cfg(not(unix))]
        {
            same
        }
    }
}
impl Eq for ResolvedContainer {}

impl ResolvedContainer {
    #[cfg(unix)]
    #[allow(dead_code)]
    pub(crate) fn apple_artifacts(&self) -> std::io::Result<&crate::AppleArtifactSet> {
        let artifacts = self.apple_artifacts.as_ref().ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "Apple artifact binding unavailable",
            )
        })?;
        artifacts.verify()?;
        Ok(artifacts)
    }

    /// The concrete runtime to launch.
    #[must_use]
    pub fn runtime(&self) -> ContainerRuntime {
        self.runtime
    }

    /// The approved absolute executable path for the runtime.
    #[must_use]
    pub fn runner_path(&self) -> &Path {
        &self.runner_path
    }

    /// The exact image admitted for this runner.
    #[must_use]
    pub fn image(&self) -> &str {
        &self.image
    }

    /// The engine endpoint selected by composition, if any.
    #[must_use]
    pub fn endpoint(&self) -> Option<&str> {
        self.endpoint.as_deref()
    }

    /// Container-internal settings of the node that will run.
    #[must_use]
    pub fn guest(&self) -> &GuestSettings {
        &self.guest
    }

    /// Attach the node's validated container-internal settings.
    #[must_use]
    pub fn with_guest(mut self, guest: GuestSettings) -> Self {
        self.guest = guest;
        self
    }
}

pub(crate) fn valid_runner_path(path: &Path) -> bool {
    path.to_str()
        .and_then(|path| path.strip_prefix('/'))
        .is_some_and(|path| {
            path.len() <= 4095
                && noko_fsafe::valid_rel(path)
                && !path.bytes().any(|byte| byte.is_ascii_control())
        })
}

/// Only a local Unix socket: a remote engine cannot honor local isolation.
pub(crate) fn valid_endpoint(endpoint: &str) -> bool {
    endpoint.strip_prefix("unix://").is_some_and(|path| {
        path.len() <= 4095
            && Path::new(path).is_absolute()
            && !path.chars().any(|c| c.is_whitespace() || c.is_control())
    })
}

pub(crate) fn valid_image(image: &str) -> bool {
    image.len() <= 1024
        && image
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && image.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b':' | b'@' | b'.' | b'_' | b'-')
        })
}

pub(crate) fn valid_profile(name: &str) -> bool {
    name.len() <= 64
        && name
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
        && !reserved_profile_name(name)
}

pub(crate) fn reserved_profile_name(name: &str) -> bool {
    matches!(name, "default" | "auto") || ContainerRuntime::parse(name).is_some()
}
