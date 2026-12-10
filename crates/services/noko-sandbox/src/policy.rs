//! Admission for strict sandbox launches. Host paths and environment are injected.

mod paths;

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
};

use crate::{EnvMap, PluginRootAccess};
use noko_fsafe::Identity;
use paths::{AdmittedPath, Requirement, admit, overlaps, reserved};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SandboxBackend {
    Auto,
    Seatbelt,
    Bubblewrap,
    Container,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SandboxIpcProfile {
    GeneralCommand,
    PluginIpc,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NetworkPolicy {
    Denied,
    EgressAllowed,
}

/// Inputs supplied explicitly by the caller. Environment values are not debug-printed.
#[derive(Clone)]
pub struct SandboxPolicy {
    pub backend: SandboxBackend,
    pub ipc: SandboxIpcProfile,
    pub network: NetworkPolicy,
    pub working_dir: PathBuf,
    pub read_paths: Vec<PathBuf>,
    pub write_paths: Vec<PathBuf>,
    /// Paths whose contents must remain read-only even within writable roots.
    ///
    /// Path-based denies do not prevent writes through pre-existing hard-link
    /// aliases. D-P7-GIT-EXEC-HARDEN must account for such aliases separately.
    /// Linux requires each deny target to exist at launch; callers protecting
    /// Git metadata must create `config.worktree`, `hooks/`, and `info/` first.
    pub deny_write_paths: Vec<PathBuf>,
    pub credential_paths: Vec<PathBuf>,
    pub environment: HashMap<String, String>,
}

/// Trusted host roots supplied by the composition root.
#[derive(Clone)]
pub struct HostPaths {
    pub app_root: PathBuf,
    pub owner_home: PathBuf,
    pub state_dir: PathBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum SandboxError {
    #[error("sandbox policy blocked: {0}")]
    PolicyBlocked(&'static str),
}

/// A validated mount and environment plan, with no host-environment inheritance.
///
/// Backend code must use the physical paths returned here. Present filesystem
/// bindings are checked during admission; a backend that stages files or
/// defers launch must revalidate with the current host inputs before use.
pub struct ValidatedPolicy {
    backend: SandboxBackend,
    ipc: SandboxIpcProfile,
    network: NetworkPolicy,
    working_dir: PathBuf,
    read_paths: Vec<PathBuf>,
    write_paths: Vec<PathBuf>,
    deny_write_paths: Vec<PathBuf>,
    credential_paths: Vec<PathBuf>,
    state_dir: PathBuf,
    home_dir: PathBuf,
    temp_dir: PathBuf,
    reserved_owner_paths: Vec<PathBuf>,
    plugin_socket: Option<PathBuf>,
    mount_identities: HashMap<PathBuf, Identity>,
    environment: EnvMap,
}

impl ValidatedPolicy {
    #[must_use]
    pub const fn backend(&self) -> SandboxBackend {
        self.backend
    }
    #[must_use]
    pub const fn ipc(&self) -> SandboxIpcProfile {
        self.ipc
    }
    #[must_use]
    pub const fn network(&self) -> NetworkPolicy {
        self.network
    }
    #[must_use]
    pub fn working_dir(&self) -> &Path {
        &self.working_dir
    }
    #[must_use]
    pub fn read_paths(&self) -> &[PathBuf] {
        &self.read_paths
    }
    #[must_use]
    pub fn write_paths(&self) -> &[PathBuf] {
        &self.write_paths
    }
    #[must_use]
    pub fn deny_write_paths(&self) -> &[PathBuf] {
        &self.deny_write_paths
    }
    #[must_use]
    pub fn credential_paths(&self) -> &[PathBuf] {
        &self.credential_paths
    }
    #[must_use]
    pub fn state_dir(&self) -> &Path {
        &self.state_dir
    }
    #[must_use]
    pub fn home_dir(&self) -> &Path {
        &self.home_dir
    }
    #[must_use]
    pub fn temp_dir(&self) -> &Path {
        &self.temp_dir
    }
    #[must_use]
    pub fn reserved_owner_paths(&self) -> &[PathBuf] {
        &self.reserved_owner_paths
    }
    #[must_use]
    pub fn plugin_socket(&self) -> Option<&Path> {
        self.plugin_socket.as_deref()
    }
    pub(crate) fn mount_identity(&self, path: &Path) -> Option<Identity> {
        self.mount_identities.get(path).copied()
    }
    pub(crate) fn credential_source(
        &self,
        path: &Path,
    ) -> Result<(PathBuf, Identity), SandboxError> {
        let source = admit(path, Requirement::Entry)?;
        let identity = self
            .mount_identity(&source.physical)
            .filter(|identity| {
                Some(*identity) == source.identity
                    && self.credential_paths.contains(&source.physical)
            })
            .ok_or_else(|| denied("credential source is no longer admitted"))?;
        Ok((source.physical, identity))
    }
    #[must_use]
    pub fn environment(&self) -> &EnvMap {
        &self.environment
    }
    #[must_use]
    pub const fn inherit_env(&self) -> bool {
        false
    }
}

fn denied(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}

pub(crate) fn runtime_directory(
    path: &Path,
    allow_missing: bool,
) -> Result<(PathBuf, Option<Identity>), SandboxError> {
    let requirement = if allow_missing {
        Requirement::DirectoryOrMissing
    } else {
        Requirement::Directory
    };
    let directory = admit(path, requirement)?;
    Ok((directory.physical, directory.identity))
}

/// Check caller mounts, implicit writable roots, and environment before launch.
pub fn validate_sandbox_policy(
    policy: &SandboxPolicy,
    paths: &HostPaths,
) -> Result<ValidatedPolicy, SandboxError> {
    validate_with_working_access(policy, paths, PluginRootAccess::Writable)
}

pub(crate) fn validate_with_working_access(
    policy: &SandboxPolicy,
    paths: &HostPaths,
    access: PluginRootAccess,
) -> Result<ValidatedPolicy, SandboxError> {
    // A command can run before the host application has created its IPC root.
    // Still reserve its prospective control paths even when it does not exist.
    let app_requirement = if policy.ipc == SandboxIpcProfile::GeneralCommand
        && access != PluginRootAccess::Writable
    {
        Requirement::DirectoryOrMissing
    } else {
        Requirement::Directory
    };
    let app = admit(&paths.app_root, app_requirement)?;
    let owner_home = admit(&paths.owner_home, Requirement::Directory)?;
    let state = admit(&paths.state_dir, Requirement::Directory)?;
    let working = admit(&policy.working_dir, Requirement::Directory)?;
    let home = admit(&state.logical.join("home"), Requirement::DirectoryOrMissing)?;
    let temp = admit(&state.logical.join("tmp"), Requirement::DirectoryOrMissing)?;
    // Keep generated roots under the admitted physical state directory.
    if home.physical.parent() != Some(state.physical.as_path())
        || temp.physical.parent() != Some(state.physical.as_path())
    {
        return Err(denied(
            "isolated home and temporary directory require the state root",
        ));
    }

    let owner_paths = [
        reserved(&app, "control.sock")?,
        reserved(&app, "operator")?,
        reserved(&app, "api-auth")?,
        reserved(&owner_home, ".noko/web-auth")?,
    ];
    let socket_reservation = reserved(&app, "plugin/plugin-api.sock")?;
    let plugin_socket = if policy.ipc == SandboxIpcProfile::PluginIpc {
        let socket = admit(&socket_reservation.logical, Requirement::Socket)?;
        if owner_paths.iter().any(|owner| overlaps(&socket, owner)) {
            return Err(denied("plugin socket overlaps an owner control path"));
        }
        Some(socket)
    } else {
        None
    };

    let mut reads = admit_all(&policy.read_paths, Requirement::EntryOrMissing)?;
    let credentials = admit_all(&policy.credential_paths, Requirement::Entry)?;
    let mut writes = admit_all(&policy.write_paths, Requirement::EntryOrMissing)?;
    let write_denies = admit_all(&policy.deny_write_paths, Requirement::EntryOrMissing)?;
    writes.extend([state.clone(), home.clone(), temp.clone()]);
    match access {
        PluginRootAccess::Writable => writes.push(working.clone()),
        PluginRootAccess::ExplicitWrites => reads.push(working.clone()),
        PluginRootAccess::ReadOnly => {
            if writes.iter().any(|write| overlaps(&working, write)) {
                return Err(denied(
                    "read-only plugin working directory overlaps a writable mount",
                ));
            }
            reads.push(working.clone());
        }
    }
    if policy.backend == SandboxBackend::Container && !write_denies.is_empty() {
        return Err(denied(
            "container backend cannot enforce nested write denies",
        ));
    }
    if reads
        .iter()
        .chain(&writes)
        .chain(&write_denies)
        .chain(&credentials)
        .any(|mount| {
            owner_paths
                .iter()
                .chain([&socket_reservation])
                .any(|reservation| overlaps(mount, reservation))
        })
    {
        return Err(denied("sandbox path overlaps a reserved host path"));
    }
    if credentials
        .iter()
        .any(|credential| writes.iter().any(|write| overlaps(credential, write)))
    {
        return Err(denied("credential overlaps a writable sandbox path"));
    }
    let environment = child_environment(
        &policy.environment,
        &home.physical,
        &temp.physical,
        plugin_socket
            .as_ref()
            .map(|socket| socket.physical.as_path()),
    )?;
    let mut mount_identities = HashMap::new();
    for mount in reads
        .iter()
        .chain(&writes)
        .chain(&write_denies)
        .chain(&credentials)
        .chain(plugin_socket.iter())
    {
        if let Some(identity) = mount.identity
            && mount_identities
                .insert(mount.physical.clone(), identity)
                .is_some_and(|previous| previous != identity)
        {
            return Err(denied("sandbox mount changed during policy admission"));
        }
    }
    let mut reserved_owner_paths: Vec<_> = owner_paths
        .into_iter()
        .flat_map(|owner| [owner.logical, owner.physical])
        .collect();
    reserved_owner_paths.sort_unstable();
    reserved_owner_paths.dedup();
    Ok(ValidatedPolicy {
        backend: policy.backend,
        ipc: policy.ipc,
        network: policy.network,
        working_dir: working.physical,
        read_paths: physical_paths(reads),
        write_paths: physical_paths(writes),
        deny_write_paths: physical_paths(write_denies),
        credential_paths: physical_paths(credentials),
        state_dir: state.physical,
        home_dir: home.physical,
        temp_dir: temp.physical,
        reserved_owner_paths,
        plugin_socket: plugin_socket.map(|socket| socket.physical),
        mount_identities,
        environment,
    })
}

fn admit_all(
    paths: &[PathBuf],
    requirement: Requirement,
) -> Result<Vec<AdmittedPath>, SandboxError> {
    paths.iter().map(|path| admit(path, requirement)).collect()
}

fn physical_paths(paths: Vec<AdmittedPath>) -> Vec<PathBuf> {
    let mut physical: Vec<_> = paths.into_iter().map(|path| path.physical).collect();
    physical.sort_unstable();
    physical.dedup();
    physical
}

fn child_environment(
    requested: &HashMap<String, String>,
    home: &Path,
    temp: &Path,
    plugin_socket: Option<&Path>,
) -> Result<EnvMap, SandboxError> {
    let mut environment = EnvMap::new();
    for (name, value) in requested {
        if !valid_environment_key(name) || value.contains('\0') {
            return Err(denied(
                "sandbox environment contains an invalid or runtime-owned entry",
            ));
        }
        environment.insert(name.clone(), value.clone());
    }
    for (name, path) in [
        ("HOME", home),
        ("TMPDIR", temp),
        ("TMP", temp),
        ("TEMP", temp),
    ]
    .into_iter()
    .chain(plugin_socket.map(|path| ("NOKO_SOCKET_PATH", path)))
    {
        let path = path
            .to_str()
            .ok_or_else(|| denied("sandbox path is not valid UTF-8"))?;
        environment.insert(name.to_owned(), path.to_owned());
    }
    Ok(environment)
}

pub use crate::grant_name::granted_environment_name_allowed;

fn valid_environment_key(name: &str) -> bool {
    name.bytes()
        .next()
        .is_some_and(|byte| byte.is_ascii_alphabetic() || byte == b'_')
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
        && !matches!(
            name,
            "HOME"
                | "TMPDIR"
                | "TMP"
                | "TEMP"
                | "NOKO_SOCKET_PATH"
                | "NOKO_API_URL"
                | "NOKO_BIN_PATH"
                | "NOKO_STATE_DIR"
                | "NOKO_WORKFLOW_WORKING_DIR"
                | "NOKO_ARTIFACT_DIR"
                | "RIELA_ADDON_STATE_DIR"
                | "VEMNA_ADDON_STATE_DIR"
        )
        && ![
            "LD_",
            "DYLD_",
            "NOKO_PLUGIN_",
            "NOKO_SANDBOX_",
            "NOKO_CONTAINER_",
            "NOKO_DEFAULT_CONTAINER_",
            "RIELA_SANDBOX_",
            "RIELA_CONTAINER_",
        ]
        .iter()
        .any(|prefix| name.starts_with(prefix))
}

#[cfg(test)]
mod tests;
