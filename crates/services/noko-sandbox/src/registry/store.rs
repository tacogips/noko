//! Durable management of the host container registry.
#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{OwnerCheck, Root, check_owner_policy, current_euid};

use super::{
    ContainerRegistry, MAX_PROFILES, REGISTRY_FILE, Registration, RegistryDefault, RegistryFile,
};
use crate::container::{ContainerError, ContainerRuntime, reserved_profile_name};

/// A named registry profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProfileView {
    pub name: String,
    pub runtime: ContainerRuntime,
    pub image: String,
    pub runner_path: Option<PathBuf>,
    pub is_default: bool,
}

/// A requested default configuration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DefaultSelection {
    Profile(String),
    Runtime {
        runtime: ContainerRuntime,
        image: String,
        runner_path: Option<PathBuf>,
    },
}

/// The current default configuration.
pub type DefaultView = DefaultSelection;

/// A mutable snapshot backed by the private registry file.
pub struct ContainerRegistryStore {
    path: PathBuf,
    registry: ContainerRegistry,
}

impl ContainerRegistryStore {
    /// Open an existing private application directory and its registry.
    pub fn open(app_root: &Path) -> Result<Self, ContainerError> {
        let registry = ContainerRegistry::load(app_root)?;
        Ok(Self {
            path: app_root.to_path_buf(),
            registry,
        })
    }

    /// Return profiles in name order.
    pub fn list(&self) -> Vec<ProfileView> {
        self.registry
            .profiles
            .keys()
            .filter_map(|name| self.show(name))
            .collect()
    }

    /// Return one profile from this snapshot.
    pub fn show(&self, name: &str) -> Option<ProfileView> {
        let entry = self.registry.profiles.get(name)?;
        Some(ProfileView {
            name: name.to_owned(),
            runtime: entry.runtime,
            image: entry.image.clone(),
            runner_path: entry.runner_path.clone(),
            is_default: matches!(&self.registry.default, Some(RegistryDefault::Profile(default)) if default == name),
        })
    }

    /// Return the selected default from this snapshot.
    pub fn default_view(&self) -> Option<DefaultView> {
        self.registry.default.as_ref().map(|default| match default {
            RegistryDefault::Profile(name) => DefaultSelection::Profile(name.clone()),
            RegistryDefault::Runtime(entry) => DefaultSelection::Runtime {
                runtime: entry.runtime,
                image: entry.image.clone(),
                runner_path: entry.runner_path.clone(),
            },
        })
    }

    /// Register or replace a profile.
    pub fn register(
        &mut self,
        name: &str,
        runtime: ContainerRuntime,
        image: String,
        runner_path: Option<PathBuf>,
        replace: bool,
    ) -> Result<(), ContainerError> {
        validate_name(name)?;
        let entry = registration(runtime, image, runner_path)?;
        self.change(|registry| {
            if registry.profiles.contains_key(name) && !replace {
                return Err(ContainerError::InvalidRegistry("profile already exists"));
            }
            if !registry.profiles.contains_key(name) && registry.profiles.len() >= MAX_PROFILES {
                return Err(ContainerError::InvalidRegistry("number of profiles"));
            }
            registry.profiles.insert(name.to_owned(), entry);
            Ok(())
        })
    }

    /// Remove a profile, optionally clearing a reference from the default.
    pub fn remove(&mut self, name: &str, force: bool) -> Result<(), ContainerError> {
        self.change(|registry| {
            if !registry.profiles.contains_key(name) { return Err(ContainerError::ProfileUnavailable); }
            if matches!(&registry.default, Some(RegistryDefault::Profile(default)) if default == name) {
                if !force { return Err(ContainerError::InvalidRegistry("profile is default")); }
                registry.default = None;
            }
            registry.profiles.remove(name);
            Ok(())
        })
    }

    /// Select a profile or concrete runtime as default.
    pub fn set_default(&mut self, selection: DefaultSelection) -> Result<(), ContainerError> {
        self.change(|registry| {
            registry.default = Some(match selection {
                DefaultSelection::Profile(name) => {
                    if !registry.profiles.contains_key(&name) {
                        return Err(ContainerError::ProfileUnavailable);
                    }
                    RegistryDefault::Profile(name)
                }
                DefaultSelection::Runtime {
                    runtime,
                    image,
                    runner_path,
                } => RegistryDefault::Runtime(registration(runtime, image, runner_path)?),
            });
            Ok(())
        })
    }

    /// Clear the default without removing profiles.
    pub fn clear_default(&mut self) -> Result<(), ContainerError> {
        self.change(|registry| {
            registry.default = None;
            Ok(())
        })
    }

    fn change(
        &mut self,
        change: impl FnOnce(&mut ContainerRegistry) -> Result<(), ContainerError>,
    ) -> Result<(), ContainerError> {
        let root = Root::open(&self.path, true, None).map_err(ContainerError::RegistryRead)?;
        let check_dir = OwnerCheck {
            want_dir: true,
            allowed_perm: Some(0o700),
            require_single_link: false,
        };
        check_owner_policy(
            &root.stat_at("").map_err(ContainerError::RegistryRead)?.info,
            &check_dir,
            current_euid(),
        )
        .map_err(ContainerError::RegistryRead)?;
        let (file, info) = root
            .open_lock_file("container-registry.lock", 0o600)
            .map_err(ContainerError::RegistryRead)?;
        let check_file = OwnerCheck {
            want_dir: false,
            allowed_perm: Some(0o600),
            require_single_link: true,
        };
        check_owner_policy(&info, &check_file, current_euid())
            .map_err(ContainerError::RegistryRead)?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive)
            .map_err(|_| ContainerError::InvalidRegistry("lock"))?;
        let mut registry = ContainerRegistry::load(&self.path)?;
        change(&mut registry)?;
        let file = RegistryFile {
            default: registry.default,
            profiles: registry.profiles,
        };
        let text =
            toml::to_string(&file).map_err(|_| ContainerError::InvalidRegistry("serialization"))?;
        let parsed = ContainerRegistry::parse_toml(&text)?;
        root.write_atomic(REGISTRY_FILE, text.as_bytes(), 0o600)
            .map_err(ContainerError::RegistryRead)?;
        self.registry = parsed;
        Ok(())
    }
}

fn validate_name(name: &str) -> Result<(), ContainerError> {
    if name.is_empty()
        || name.len() > 63
        || reserved_profile_name(name)
        || !name.as_bytes()[0].is_ascii_lowercase() && !name.as_bytes()[0].is_ascii_digit()
        || !name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err(ContainerError::InvalidRegistry("profile name"));
    }
    Ok(())
}

fn registration(
    runtime: ContainerRuntime,
    image: String,
    runner_path: Option<PathBuf>,
) -> Result<Registration, ContainerError> {
    if image.is_empty()
        || image.len() > 512
        || image.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(ContainerError::InvalidRegistry("image"));
    }
    let entry = Registration {
        runtime,
        image,
        runner_path,
        cgroup_manager: None,
    };
    entry.validate()?;
    Ok(entry)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::{
        ContainerInventory, ContainerSelection, ContainerTarget, DefaultContainerOverrides,
    };

    #[test]
    fn unbound_apple_registration_denies_artifacts() {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut store = ContainerRegistryStore::open(&root.path().canonicalize().unwrap()).unwrap();
        store
            .register(
                "apple",
                ContainerRuntime::AppleContainer,
                "image:tag".into(),
                None,
                false,
            )
            .unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                PathBuf::from("/synthetic/container"),
                ["image:tag".into()],
            )
            .unwrap();
        let selection = ContainerSelection::Concrete(ContainerTarget::Profile {
            name: "apple".into(),
            image: None,
            runner_path: None,
        });
        let resolved = store
            .registry
            .resolve(
                &selection,
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        assert_eq!(
            resolved.apple_artifacts().unwrap_err().kind(),
            std::io::ErrorKind::PermissionDenied
        );
    }
}
