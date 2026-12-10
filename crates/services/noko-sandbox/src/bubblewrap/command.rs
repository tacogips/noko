use std::{
    collections::BTreeMap,
    fs::{self, Metadata},
    path::{Component, Path, PathBuf},
};

use noko_fsafe::Identity;
use noko_procrun::CommandSpec;

use super::denied;
use crate::{NetworkPolicy, SandboxBackend, SandboxError, SandboxIpcProfile, ValidatedPolicy};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Access {
    ReadOnly,
    ReadWrite,
}

pub(super) struct Mount {
    pub source: PathBuf,
    pub destination: PathBuf,
    pub access: Access,
    pub identity: Identity,
}

pub(super) struct Invocation {
    pub command: CommandSpec,
    pub mounts: Vec<Mount>,
}

pub(super) fn validate_backend(backend: SandboxBackend) -> Result<(), SandboxError> {
    if matches!(backend, SandboxBackend::Auto | SandboxBackend::Bubblewrap) {
        Ok(())
    } else {
        Err(denied("policy does not select Bubblewrap"))
    }
}

pub(super) fn build(
    command: CommandSpec,
    executable: &Path,
    policy: &ValidatedPolicy,
    mounts: Vec<Mount>,
) -> Result<Invocation, SandboxError> {
    build_with_browser(command, executable, policy, mounts, false)
}

pub(super) fn build_browser(
    command: CommandSpec,
    executable: &Path,
    policy: &ValidatedPolicy,
    mounts: Vec<Mount>,
) -> Result<Invocation, SandboxError> {
    build_with_browser(command, executable, policy, mounts, true)
}

fn build_with_browser(
    mut command: CommandSpec,
    executable: &Path,
    policy: &ValidatedPolicy,
    mut mounts: Vec<Mount>,
    browser: bool,
) -> Result<Invocation, SandboxError> {
    validate_backend(policy.backend())?;
    #[cfg(unix)]
    if !command.extra_files.is_empty() {
        return Err(denied(
            "Bubblewrap cannot accept caller-provided file descriptors",
        ));
    }
    if command
        .dir
        .as_ref()
        .is_some_and(|dir| dir != policy.working_dir())
    {
        return Err(denied(
            "child working directory conflicts with sandbox policy",
        ));
    }

    let mut user_mounts = BTreeMap::new();
    for path in policy.read_paths().iter().chain(policy.credential_paths()) {
        user_mounts.insert(
            path.as_path(),
            (Access::ReadOnly, mount_identity(policy, path)?),
        );
    }
    for path in policy.write_paths() {
        user_mounts.insert(
            path.as_path(),
            (Access::ReadWrite, mount_identity(policy, path)?),
        );
    }
    for mount in &mounts {
        if [mount.source.as_path(), mount.destination.as_path()]
            .into_iter()
            .any(|path| {
                policy
                    .reserved_owner_paths()
                    .iter()
                    .any(|owner| overlaps(path, owner))
            })
        {
            return Err(denied("system mount overlaps a reserved host path"));
        }
        if user_mounts
            .keys()
            .any(|path| overlaps(&mount.destination, path))
        {
            return Err(denied("caller mount overlaps a Bubblewrap system mount"));
        }
    }
    let system_count = mounts.len();
    for (&path, &(access, identity)) in &user_mounts {
        if let Some(ancestor) = mounts[system_count..]
            .iter()
            .find(|mount| path.starts_with(&mount.destination))
        {
            // Exact mounts must not depend on mutable descendants of another
            // host bind to resolve their destinations inside the guest.
            if (access == Access::ReadWrite && ancestor.access == Access::ReadOnly)
                || policy
                    .credential_paths()
                    .iter()
                    .any(|credential| credential == path)
            {
                return Err(denied(
                    "declare credentials and nested writable mounts outside their read-only ancestor",
                ));
            }
            continue;
        }
        mounts.push(Mount {
            source: path.to_owned(),
            destination: path.to_owned(),
            access,
            identity,
        });
    }
    // Install read-only overlays after all writable mounts so nested denies win.
    // Missing entries cannot be pinned and are rejected rather than exposed.
    for path in policy.deny_write_paths() {
        if mounts.iter().any(|mount| {
            mount.access == Access::ReadWrite
                && mount.destination.starts_with(path)
                && mount.destination != *path
        }) {
            return Err(denied("write deny contains a writable mount"));
        }
        if mounts
            .iter()
            .any(|mount| mount.access == Access::ReadWrite && path.starts_with(&mount.destination))
        {
            let identity = mount_identity(policy, path)?;
            mounts.push(Mount {
                source: path.clone(),
                destination: path.clone(),
                access: Access::ReadOnly,
                identity,
            });
        }
    }
    let program = approved_program(&command.path, &mounts)?;
    let mut args = [
        "--die-with-parent",
        "--new-session",
        "--unshare-all",
        "--unshare-user",
    ]
    .map(str::to_owned)
    .to_vec();
    if !browser {
        args.extend(["--disable-userns", "--assert-userns-disabled"].map(str::to_owned));
    }
    args.extend(["--cap-drop", "ALL"].map(str::to_owned));
    if policy.network() == NetworkPolicy::EgressAllowed {
        args.push("--share-net".to_owned());
    }
    args.extend(["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"].map(str::to_owned));
    if policy.ipc() == SandboxIpcProfile::PluginIpc {
        let socket = policy
            .plugin_socket()
            .ok_or_else(|| denied("plugin IPC socket is unavailable"))?;
        if mounts
            .iter()
            .any(|mount| overlaps(&mount.destination, socket))
        {
            return Err(denied("plugin IPC socket overlaps a Bubblewrap mount"));
        }
        mounts.push(Mount {
            source: socket.to_owned(),
            destination: socket.to_owned(),
            access: Access::ReadWrite,
            identity: mount_identity(policy, socket)?,
        });
    }
    for (index, mount) in mounts.iter().enumerate() {
        let flag = match mount.access {
            Access::ReadOnly => "--ro-bind-fd",
            Access::ReadWrite => "--bind-fd",
        };
        // Procrun assigns FD 3 to the BPF program, then each mount in argv order.
        args.extend([
            flag.to_owned(),
            (4 + index).to_string(),
            path_argument(&mount.destination)?,
        ]);
    }
    args.extend([
        "--chdir".to_owned(),
        path_argument(policy.working_dir())?,
        "--seccomp".to_owned(),
        "3".to_owned(),
        "--".to_owned(),
        path_argument(&program)?,
    ]);
    args.append(&mut command.args);
    command.path = executable.to_owned();
    command.args = args;
    command.dir = None;
    command.inherit_env = policy.inherit_env();
    command.env = policy
        .environment()
        .iter()
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    command.unset_env.clear();
    command
        .validate()
        .map_err(|_| denied("invalid confined command"))?;
    Ok(Invocation { command, mounts })
}

fn approved_program(path: &Path, mounts: &[Mount]) -> Result<PathBuf, SandboxError> {
    path_argument(path)?;
    let physical = fs::canonicalize(path).map_err(|_| denied("child executable is unavailable"))?;
    if !mounts
        .iter()
        .any(|mount| mount.source == mount.destination && physical.starts_with(&mount.destination))
    {
        return Err(denied(
            "child executable is outside the approved sandbox roots",
        ));
    }
    let metadata =
        fs::symlink_metadata(&physical).map_err(|_| denied("child executable is unavailable"))?;
    if !metadata.is_file() || !has_execute(&metadata) {
        return Err(denied("child executable is unavailable"));
    }
    Ok(physical)
}

fn mount_identity(policy: &ValidatedPolicy, path: &Path) -> Result<Identity, SandboxError> {
    if is_reserved_mount(path) {
        return Err(denied("mount conflicts with the sandbox filesystem"));
    }
    policy
        .mount_identity(path)
        .ok_or_else(|| denied("Bubblewrap mount is unavailable"))
}

fn is_reserved_mount(path: &Path) -> bool {
    path.starts_with("/proc") || path.starts_with("/dev") || path == Path::new("/tmp")
}

fn overlaps(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}

pub(super) fn supports_identity_mounts(version_output: &[u8]) -> bool {
    super::bubblewrap_version_is_supported(version_output)
}

fn path_argument(path: &Path) -> Result<String, SandboxError> {
    if !path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return Err(denied("Bubblewrap path must be absolute and normalized"));
    }
    path.to_str()
        .map(str::to_owned)
        .filter(|value| !value.contains('\0'))
        .ok_or_else(|| denied("invalid Bubblewrap path"))
}

#[cfg(unix)]
fn has_execute(metadata: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    metadata.mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn has_execute(_: &Metadata) -> bool {
    false
}

#[cfg(target_os = "linux")]
#[path = "linux.rs"]
mod linux;

#[cfg(target_os = "linux")]
pub(crate) use linux::{prepare, prepare_browser};
