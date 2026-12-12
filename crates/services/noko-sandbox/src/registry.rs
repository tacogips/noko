#![forbid(unsafe_code)]

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

use noko_fsafe::{FsafeError, OwnerCheck, Root, check_owner_policy, current_euid};
use serde::{Deserialize, Serialize};

pub mod store;
pub use store::{ContainerRegistryStore, DefaultSelection, DefaultView, ProfileView};

use crate::container::{
    ContainerError, ContainerInventory, ContainerRuntime, ContainerSelection, ContainerTarget,
    ResolvedContainer, valid_image, valid_profile, valid_runner_path,
};

/// The host-owned environment snapshot supplied by the caller.
pub type EnvMap = BTreeMap<String, String>;

/// Filename under the private per-environment Noko application directory.
pub const REGISTRY_FILE: &str = "containers.toml";

const REGISTRY_BYTES: u64 = 256 * 1024;
const MAX_PROFILES: usize = 256;
/// Container defaults captured from the admitted host configuration.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DefaultContainerOverrides {
    /// Optional named profile.
    pub profile: Option<String>,
    /// Optional runtime name.
    pub runtime: Option<String>,
    /// Optional container image.
    pub image: Option<String>,
}

/// The approved container defaults and named profiles for one environment.
///
/// Set `default = "profile-name"` or use a `[default]` runtime/image table.
/// Named profiles use `[profiles.NAME]` with `runtime`, `image`, and optional
/// `runnerPath`.
#[derive(Debug, Default)]
pub struct ContainerRegistry {
    default: Option<RegistryDefault>,
    profiles: BTreeMap<String, Registration>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct RegistryFile {
    default: Option<RegistryDefault>,
    #[serde(default)]
    profiles: BTreeMap<String, Registration>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(untagged)]
enum RegistryDefault {
    Profile(String),
    Runtime(Registration),
}

/// Podman cgroup selection configured by the operator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum CgroupManager {
    Systemd,
    Cgroupfs,
    /// Requires resolution by the composition root before execution.
    Auto,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Registration {
    runtime: ContainerRuntime,
    image: String,
    runner_path: Option<PathBuf>,
    cgroup_manager: Option<CgroupManager>,
}

impl ContainerRegistry {
    /// Read a registry from an absolute private application root without following symlinks.
    ///
    /// A missing application directory or registry file represents an empty
    /// registry. Other filesystem and configuration errors are returned.
    pub fn load(app_root: &Path) -> Result<Self, ContainerError> {
        if !valid_runner_path(app_root) {
            return Err(ContainerError::InvalidRegistry("application root"));
        }
        let root = match Root::open(app_root, true, None) {
            Ok(root) => root,
            Err(error) if missing(&error) => return Ok(Self::default()),
            Err(error) => return Err(ContainerError::RegistryRead(error)),
        };
        let directory = root.stat_at("").map_err(ContainerError::RegistryRead)?;
        check_owner_policy(
            &directory.info,
            &OwnerCheck {
                want_dir: true,
                allowed_perm: Some(0o700),
                require_single_link: false,
            },
            current_euid(),
        )
        .map_err(ContainerError::RegistryRead)?;

        let file = root.read_file_checked(
            REGISTRY_FILE,
            REGISTRY_BYTES,
            &OwnerCheck {
                want_dir: false,
                allowed_perm: Some(0o600),
                require_single_link: true,
            },
        );
        let bytes = match file {
            Ok(bytes) => bytes,
            Err(error) if missing(&error) => return Ok(Self::default()),
            Err(error) => return Err(ContainerError::RegistryRead(error)),
        };
        let text =
            std::str::from_utf8(&bytes).map_err(|_| ContainerError::InvalidRegistry("encoding"))?;
        Self::parse_toml(text)
    }

    /// Parse and validate registry contents with the same bounds as the file reader.
    pub fn parse_toml(text: &str) -> Result<Self, ContainerError> {
        if text.len() as u64 > REGISTRY_BYTES {
            return Err(ContainerError::InvalidRegistry("size"));
        }
        let RegistryFile { default, profiles } =
            toml::from_str(text).map_err(|_| ContainerError::InvalidRegistry("TOML schema"))?;
        let registry = Self { default, profiles };
        if registry.profiles.len() > MAX_PROFILES {
            return Err(ContainerError::InvalidRegistry("number of profiles"));
        }
        for (name, target) in &registry.profiles {
            if !valid_profile(name) {
                return Err(ContainerError::InvalidRegistry("profile name"));
            }
            target.validate()?;
        }
        match registry.default.as_ref() {
            Some(RegistryDefault::Profile(name)) if !registry.profiles.contains_key(name) => {
                return Err(ContainerError::InvalidRegistry("default profile"));
            }
            Some(RegistryDefault::Runtime(target)) => target.validate()?,
            _ => {}
        }
        Ok(registry)
    }

    /// Resolve a typed request against the supplied host registry and inventory.
    ///
    /// Configuration overrides apply only to `Default`. They may select a named
    /// profile, override its image, or supply a concrete runtime and image.
    pub fn resolve(
        &self,
        selection: &ContainerSelection,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
    ) -> Result<ResolvedContainer, ContainerError> {
        match selection {
            ContainerSelection::Default => self.resolve_default(overrides, inventory),
            ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime,
                image,
                runner_path,
            }) => inventory.resolve(*runtime, image.as_deref(), runner_path.as_deref()),
            ContainerSelection::Concrete(ContainerTarget::Profile {
                name,
                image,
                runner_path,
            }) => {
                let profile = self.profile(name)?;
                inventory
                    .resolve(
                        profile.runtime,
                        image.as_deref().or(Some(&profile.image)),
                        runner_path.as_deref().or(profile.runner_path.as_deref()),
                    )
                    .map(|mut resolved| {
                        resolved.cgroup_manager = profile.cgroup_manager;
                        resolved
                    })
            }
        }
    }

    /// The runtime a selection names, decided without any inventory, so that
    /// engine problems can be reported before runners and images are looked up.
    /// `None` means the selection is incomplete; resolution reports why.
    #[must_use]
    pub fn selected_runtime(
        &self,
        selection: &ContainerSelection,
        overrides: &DefaultContainerOverrides,
    ) -> Option<ContainerRuntime> {
        let profile = |name: &str| self.profile(name).ok().map(|target| target.runtime);
        match selection {
            ContainerSelection::Concrete(ContainerTarget::Runtime { runtime, .. }) => {
                Some(*runtime)
            }
            ContainerSelection::Concrete(ContainerTarget::Profile { name, .. }) => profile(name),
            ContainerSelection::Default => {
                // The same precedence as `resolve_default`.
                if let Some(name) = overrides.profile.as_ref() {
                    return profile(name);
                }
                if let Some(value) = overrides.runtime.as_ref() {
                    return ContainerRuntime::parse(value);
                }
                match self.default.as_ref()? {
                    RegistryDefault::Runtime(target) => Some(target.runtime),
                    RegistryDefault::Profile(name) => profile(name),
                }
            }
        }
    }

    fn profile(&self, name: &str) -> Result<&Registration, ContainerError> {
        if !valid_profile(name) {
            return Err(ContainerError::InvalidTarget("profile name"));
        }
        self.profiles
            .get(name)
            .ok_or(ContainerError::ProfileUnavailable)
    }

    fn resolve_default(
        &self,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
    ) -> Result<ResolvedContainer, ContainerError> {
        let runtime = overrides
            .runtime
            .as_ref()
            .map(|value| {
                ContainerRuntime::parse(value)
                    .ok_or(ContainerError::InvalidDefaultEnvironment("runtime"))
            })
            .transpose()?;
        let image = overrides.image.as_ref().map(String::as_str);
        if image.is_some_and(|image| !valid_image(image)) {
            return Err(ContainerError::InvalidDefaultEnvironment("image"));
        }

        if let Some(name) = overrides.profile.as_ref() {
            if !valid_profile(name) {
                return Err(ContainerError::InvalidDefaultEnvironment("profile"));
            }
            let profile = self.profile(name)?;
            if runtime.is_some_and(|runtime| profile.runtime != runtime) {
                return Err(ContainerError::InvalidDefaultEnvironment(
                    "profile and runtime select different runtimes",
                ));
            }
            return inventory
                .resolve(
                    profile.runtime,
                    image.or(Some(&profile.image)),
                    profile.runner_path.as_deref(),
                )
                .map(|mut resolved| {
                    resolved.cgroup_manager = profile.cgroup_manager;
                    resolved
                });
        }

        let stored = match self.default.as_ref() {
            Some(RegistryDefault::Runtime(target)) => Some(target),
            Some(RegistryDefault::Profile(name)) => Some(self.profile(name)?),
            None => None,
        };
        let selected = runtime.or(stored.map(|target| target.runtime));
        let Some(runtime) = selected else {
            return Err(if image.is_some() {
                ContainerError::InvalidDefaultEnvironment("runtime")
            } else {
                ContainerError::DefaultUnavailable
            });
        };
        let same_runtime = stored.filter(|target| target.runtime == runtime);
        let image = image
            .or(same_runtime.map(|target| target.image.as_str()))
            .ok_or(ContainerError::InvalidDefaultEnvironment("image"))?;
        let runner = same_runtime.and_then(|target| target.runner_path.as_deref());
        inventory
            .resolve(runtime, Some(image), runner)
            .map(|mut resolved| {
                resolved.cgroup_manager = same_runtime.and_then(|target| target.cgroup_manager);
                resolved
            })
    }
}

impl Registration {
    fn validate(&self) -> Result<(), ContainerError> {
        if self.cgroup_manager.is_some() && self.runtime != ContainerRuntime::Podman {
            return Err(ContainerError::InvalidRegistry(
                "cgroup manager requires podman",
            ));
        }
        if !valid_image(&self.image) {
            return Err(ContainerError::InvalidRegistry("image"));
        }
        if self
            .runner_path
            .as_deref()
            .is_some_and(|path| !valid_runner_path(path))
        {
            return Err(ContainerError::InvalidRegistry("runner path"));
        }
        Ok(())
    }
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}
