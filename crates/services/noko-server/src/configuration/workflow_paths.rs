//! Host-approved workflow directory and profile storage authority.

use std::path::{Component, Path, PathBuf};

use noko_fsafe::{FsafeError, Identity, Root, current_euid};
use noko_graphql::configuration::{ConfigurationError, WorkflowStorageConfiguration};
use serde::{Deserialize, Serialize};

#[cfg(unix)]
mod provisioning;

#[cfg(unix)]
pub(super) use provisioning::ProvisionedDirectories;
#[cfg(not(unix))]
pub(super) struct ProvisionedDirectories;
#[cfg(not(unix))]
impl ProvisionedDirectories {
    pub(super) fn verify(&self) -> Result<(), ConfigurationError> {
        Err(ConfigurationError::Unavailable)
    }
}

const PATH_LIMIT: usize = 4096;
const DIRECTORY_LIMIT: usize = 128;
const STORAGE_CHILDREN: [&str; 2] = ["workflows", "packages"];
const CLI_STORAGE_CHILDREN: [&str; 4] = [
    "workflows",
    "packages",
    "temporary-workflows",
    "workflow-state",
];

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct WorkflowPathState {
    #[serde(default)]
    additional_directories: Vec<PathBuf>,
    #[serde(default)]
    storage_override: Option<PathBuf>,
}

/// An active profile's admitted paths from one authoritative configuration generation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowPathsSnapshot {
    pub revision: i32,
    pub profile: String,
    pub additional_directories: Vec<PathBuf>,
    pub storage_directory: PathBuf,
    pub default_storage_directory: PathBuf,
    pub cli_workflow_home: PathBuf,
}

impl WorkflowPathsSnapshot {
    /// Definitions root under the effective storage directory.
    #[must_use]
    pub fn workflows_root(&self) -> PathBuf {
        self.storage_directory.join("workflows")
    }

    /// Packages root under the effective storage directory.
    #[must_use]
    pub fn packages_root(&self) -> PathBuf {
        self.storage_directory.join("packages")
    }

    pub(super) fn project(&self) -> WorkflowStorageConfiguration {
        WorkflowStorageConfiguration {
            directory: self.storage_directory.to_string_lossy().into_owned(),
            default_directory: self
                .default_storage_directory
                .to_string_lossy()
                .into_owned(),
            is_default: self.storage_directory == self.default_storage_directory,
            cli_workflow_home: self.cli_workflow_home.to_string_lossy().into_owned(),
        }
    }
}

/// Directory grants selected by the host. Writable grants exclude the profile-default tree.
pub struct WorkflowPathPolicy {
    profiles: GrantedRoot,
    home: PathBuf,
    cli_home: PathBuf,
    cli_blocked: Vec<PathBuf>,
    read_roots: Vec<GrantedRoot>,
    storage_roots: Vec<GrantedRoot>,
}

impl WorkflowPathPolicy {
    /// Bind existing host-approved directories. Defaults live at `profiles_root/<profile>`.
    /// `home` is used for `~/` expansion. `cli_workflow_home` may be absent.
    pub fn new(
        profiles_root: &Path,
        home: &Path,
        cli_workflow_home: &Path,
        read_roots: &[PathBuf],
        storage_roots: &[PathBuf],
    ) -> Result<Self, ConfigurationError> {
        let profiles = GrantedRoot::new(profiles_root, true)?;
        let home = GrantedRoot::new(home, false)?.path;
        let cli_home = normalize_absolute(cli_workflow_home)?;
        let physical_cli_home = match cli_home.canonicalize() {
            Ok(path) => Some(normalize_absolute(&path)?),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(_) => return Err(ConfigurationError::Invalid),
        };
        let mut cli_blocked = vec![cli_home.clone()];
        if let Some(path) = physical_cli_home
            && path != cli_home
        {
            cli_blocked.push(path);
        }
        // Treat system aliases in trusted host inputs as a property of admission.
        // Request paths are always walked without following symlinks.
        let read_roots = read_roots
            .iter()
            .map(|path| GrantedRoot::new(path, false))
            .collect::<Result<Vec<_>, _>>()?;
        let storage_roots = storage_roots
            .iter()
            .map(|path| GrantedRoot::new(path, true))
            .collect::<Result<Vec<_>, _>>()?;
        let policy = Self {
            profiles,
            home,
            cli_home,
            cli_blocked,
            read_roots,
            storage_roots,
        };
        policy.separate_from_cli(&policy.profiles.path)?;
        for allowed in &policy.storage_roots {
            policy.separate_from_cli(&allowed.path)?;
            if overlaps(&allowed.path, &policy.profiles.path) {
                return Err(ConfigurationError::Invalid);
            }
        }
        Ok(policy)
    }

    fn requested(&self, value: &str) -> Result<PathBuf, ConfigurationError> {
        let value = value.trim();
        if let Some(relative) = value.strip_prefix("~/") {
            normalize_absolute(&self.home.join(relative.trim_start_matches('/')))
        } else if value == "~" {
            Ok(self.home.clone())
        } else {
            normalize_absolute(Path::new(value))
        }
    }

    fn separate_from_cli(&self, path: &Path) -> Result<(), ConfigurationError> {
        for cli in &self.cli_blocked {
            if cli.starts_with(path)
                || CLI_STORAGE_CHILDREN
                    .iter()
                    .any(|child| overlaps(path, &cli.join(child)))
            {
                return Err(ConfigurationError::Invalid);
            }
        }
        Ok(())
    }

    fn read_directory(&self, path: &Path) -> Result<(), ConfigurationError> {
        self.separate_from_cli(path)?;
        let (grant, relative) = grant_for(path, &self.read_roots)?;
        grant
            .open()?
            .open_dir(relative.to_str().ok_or(ConfigurationError::Invalid)?)
            .map_err(|_| ConfigurationError::Invalid)?;
        Ok(())
    }

    pub(super) fn instance_path(
        &self,
        value: &str,
        directory: bool,
    ) -> Result<String, ConfigurationError> {
        let path = self.requested(value)?;
        if directory {
            self.read_directory(&path)?;
        } else {
            self.separate_from_cli(&path)?;
            let (grant, relative) = grant_for(&path, &self.read_roots)?;
            grant
                .open()?
                .read_file(
                    relative.to_str().ok_or(ConfigurationError::Invalid)?,
                    4 * 1024 * 1024,
                )
                .map_err(|_| ConfigurationError::Invalid)?;
        }
        path.to_str()
            .map(str::to_owned)
            .ok_or(ConfigurationError::Invalid)
    }

    fn storage_grant<'a>(
        &'a self,
        path: &'a Path,
        default: &Path,
    ) -> Result<(&'a GrantedRoot, &'a Path), ConfigurationError> {
        self.separate_from_cli(path)?;
        if path == default {
            return Ok((
                &self.profiles,
                path.strip_prefix(&self.profiles.path)
                    .map_err(|_| ConfigurationError::Invalid)?,
            ));
        }
        grant_for(path, &self.storage_roots)
    }

    pub(super) fn add(
        &self,
        state: &mut WorkflowPathState,
        requested: &str,
    ) -> Result<(), ConfigurationError> {
        let path = self.requested(requested)?;
        self.read_directory(&path)?;
        if let Err(index) = state.additional_directories.binary_search(&path) {
            if state.additional_directories.len() >= DIRECTORY_LIMIT {
                return Err(ConfigurationError::Invalid);
            }
            state.additional_directories.insert(index, path);
        }
        Ok(())
    }

    pub(super) fn set_storage(
        &self,
        state: &mut WorkflowPathState,
        profile: &str,
        requested: Option<&str>,
    ) -> Result<ProvisionedDirectories, ConfigurationError> {
        let default = self.profiles.path.join(profile);
        let directory = match requested.map(str::trim).filter(|value| !value.is_empty()) {
            Some(requested) => self.requested(requested)?,
            None => default.clone(),
        };
        let (grant, relative) = self.storage_grant(&directory, &default)?;
        let provisioned = Self::provision(grant, relative)?;
        state.storage_override = (directory != default).then_some(directory);
        Ok(provisioned)
    }

    #[cfg(unix)]
    fn provision(
        grant: &GrantedRoot,
        relative: &Path,
    ) -> Result<ProvisionedDirectories, ConfigurationError> {
        ProvisionedDirectories::new(grant, relative)
    }

    #[cfg(not(unix))]
    fn provision(_: &GrantedRoot, _: &Path) -> Result<ProvisionedDirectories, ConfigurationError> {
        Err(ConfigurationError::Unavailable)
    }

    pub(super) fn snapshot(
        &self,
        state: &WorkflowPathState,
        profile: &str,
        revision: i32,
    ) -> Result<WorkflowPathsSnapshot, ConfigurationError> {
        if state.additional_directories.len() > DIRECTORY_LIMIT
            || state
                .additional_directories
                .windows(2)
                .any(|pair| pair[0] >= pair[1])
        {
            return Err(ConfigurationError::IoFailure);
        }
        for path in &state.additional_directories {
            if normalize_absolute(path).as_ref().ok() != Some(path)
                || self.read_directory(path).is_err()
            {
                return Err(ConfigurationError::IoFailure);
            }
        }
        let default = self.profiles.path.join(profile);
        let directory = state.storage_override.as_ref().unwrap_or(&default);
        if normalize_absolute(directory).as_ref().ok() != Some(directory) {
            return Err(ConfigurationError::IoFailure);
        }
        let (grant, relative) = self
            .storage_grant(directory, &default)
            .map_err(|_| ConfigurationError::IoFailure)?;
        verify_storage(grant, relative, directory == &default)
            .map_err(|_| ConfigurationError::IoFailure)?;

        Ok(WorkflowPathsSnapshot {
            revision,
            profile: profile.to_owned(),
            additional_directories: state.additional_directories.clone(),
            storage_directory: directory.clone(),
            default_storage_directory: default,
            cli_workflow_home: self.cli_home.clone(),
        })
    }
}

fn grant_for<'a>(
    path: &'a Path,
    grants: &'a [GrantedRoot],
) -> Result<(&'a GrantedRoot, &'a Path), ConfigurationError> {
    grants
        .iter()
        .filter_map(|root| {
            path.strip_prefix(&root.path)
                .ok()
                .map(|relative| (root, relative))
        })
        .max_by_key(|(root, _)| root.path.components().count())
        .ok_or(ConfigurationError::Invalid)
}

fn normalize_absolute(path: &Path) -> Result<PathBuf, ConfigurationError> {
    let text = path.to_str().ok_or(ConfigurationError::Invalid)?;
    if !path.is_absolute()
        || text.len() > PATH_LIMIT
        || text.chars().any(char::is_control)
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(ConfigurationError::Invalid);
    }
    let normalized: PathBuf = path.components().collect();
    if normalized == Path::new("/") {
        return Err(ConfigurationError::Invalid);
    }
    Ok(normalized)
}

fn overlaps(left: &Path, right: &Path) -> bool {
    left.starts_with(right) || right.starts_with(left)
}

struct GrantedRoot {
    path: PathBuf,
    identity: Identity,
    writable: bool,
}

impl GrantedRoot {
    fn new(path: &Path, writable: bool) -> Result<Self, ConfigurationError> {
        let original = normalize_absolute(path)?;
        let path = normalize_absolute(
            &original
                .canonicalize()
                .map_err(|_| ConfigurationError::Invalid)?,
        )?;
        let root = Root::open(&path, true, None).map_err(|_| ConfigurationError::Invalid)?;
        if writable {
            verify_owner(&root)?;
        }
        Ok(Self {
            path,
            identity: root.identity(),
            writable,
        })
    }

    fn open(&self) -> Result<Root, ConfigurationError> {
        let root = Root::open(&self.path, true, None).map_err(|_| ConfigurationError::IoFailure)?;
        if root.identity() != self.identity {
            return Err(ConfigurationError::IoFailure);
        }
        if self.writable {
            verify_owner(&root)?;
        }
        Ok(root)
    }
}

fn verify_owner(root: &Root) -> Result<(), ConfigurationError> {
    let info = root
        .stat_at("")
        .map_err(|_| ConfigurationError::IoFailure)?
        .info;
    if info.uid != current_euid()
        || info.mode & 0o722 != 0o700
        || root
            .has_extended_acl()
            .map_err(|_| ConfigurationError::IoFailure)?
    {
        return Err(ConfigurationError::Invalid);
    }
    Ok(())
}

fn verify_storage(
    grant: &GrantedRoot,
    relative: &Path,
    allow_missing: bool,
) -> Result<(), ConfigurationError> {
    let mut root = grant.open()?;
    let open = |parent: &Root, name: &str| match parent.open_dir(name) {
        Ok(dir) => {
            verify_owner(&dir)?;
            Ok(Some(dir))
        }
        Err(FsafeError::Io { source, .. })
            if allow_missing && source.kind() == std::io::ErrorKind::NotFound =>
        {
            Ok(None)
        }
        Err(_) => Err(ConfigurationError::Invalid),
    };
    for component in relative.components() {
        let name = component
            .as_os_str()
            .to_str()
            .ok_or(ConfigurationError::Invalid)?;
        let Some(child) = open(&root, name)? else {
            return Ok(());
        };
        root = child;
    }
    for child in STORAGE_CHILDREN {
        open(&root, child)?;
    }
    Ok(())
}
