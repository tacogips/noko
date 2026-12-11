//! Prepared, read-only plugin commands without host IPC credentials.

use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FileInfo, Identity};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, StreamKind};
use tokio_util::sync::CancellationToken;

use crate::{
    HostPaths, NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxError, SandboxIpcProfile,
    SandboxPolicy,
    plugin_launch::{path_info, prepare_confined, require_executable, same_binding},
    policy::validate_with_working_access,
};

type OutputCallback = Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>;

const COMMAND_ENVIRONMENT: &[&str] = &[
    "NOKO_PLUGIN_ID",
    "NOKO_PLUGIN_ROOT",
    "NOKO_PLUGIN_CONFIG_DIR",
    "NOKO_PLUGIN_STATE_DIR",
];
const FORBIDDEN: &[&str] = &[
    "NOKO_PLUGIN_AUTH_TOKEN",
    "NOKO_SOCKET_PATH",
    "NOKO_API_URL",
    "NOKO_BIN_PATH",
];

/// A verified plugin command with no host IPC capability or bearer.
#[must_use]
pub struct PreparedPluginCommandLaunch {
    command: CommandSpec,
    bindings: Vec<(PathBuf, FileInfo)>,
    executable: PathBuf,
    executable_identity: Identity,
    #[cfg(target_os = "macos")]
    staged: Option<StagedExecutable>,
    #[cfg(target_os = "linux")]
    digest: [u8; 32],
}

/// Admit and probe a read-only, network-denied plugin command.
pub async fn prepare_plugin_command_launch(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    executable_identity: Identity,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<PreparedPluginCommandLaunch, SandboxError> {
    if policy.ipc != SandboxIpcProfile::GeneralCommand
        || policy.network != NetworkPolicy::Denied
        || !policy.credential_paths.is_empty()
        || !(policy.backend == SandboxBackend::Auto
            || matches!(
                (policy.backend, std::env::consts::OS),
                (SandboxBackend::Seatbelt, "macos") | (SandboxBackend::Bubblewrap, "linux")
            ))
        || !command.extra_files.is_empty()
        || command
            .stdin
            .as_ref()
            .is_some_and(|stdin| stdin.len() > 8 * 1024 * 1024)
        || policy
            .environment
            .keys()
            .any(|key| FORBIDDEN.contains(&key.as_str()))
    {
        return Err(SandboxError::PolicyBlocked("invalid plugin command policy"));
    }
    let validated = validate_with_working_access(policy, host, PluginRootAccess::ReadOnly)?;
    if validated.plugin_socket().is_some() {
        return Err(SandboxError::PolicyBlocked("plugin command cannot use IPC"));
    }
    #[cfg(target_os = "macos")]
    let (policy, command, executable_identity, staged) = {
        require_executable(&command.path, executable_identity)?;
        let mut policy = policy.clone();
        let mut command = command;
        let staged = StagedExecutable::create(&command.path, executable_identity, &host.app_root)?;
        let path = staged.directory.join("executable");
        let identity = path_info(&path)?.identity;
        staged.protect_policy(&mut policy, host, PluginRootAccess::ReadOnly)?;
        policy.read_paths.push(path.clone());
        command.path = path;
        (policy, command, identity, Some(staged))
    };
    #[cfg(target_os = "macos")]
    let policy = &policy;
    #[allow(unused_mut)] // Linux attaches the verified executable descriptor.
    let (mut command, bindings, executable, executable_identity) = prepare_confined(
        policy,
        host,
        command,
        PluginRootAccess::ReadOnly,
        executable_identity,
        runner,
        cancel,
        SandboxIpcProfile::GeneralCommand,
    )
    .await?;
    #[cfg(target_os = "linux")]
    let digest = pin_linux_executable(&mut command, &executable, executable_identity)?;
    Ok(PreparedPluginCommandLaunch {
        command,
        bindings,
        executable,
        executable_identity,
        #[cfg(target_os = "macos")]
        staged,
        #[cfg(target_os = "linux")]
        digest,
    })
}

impl PreparedPluginCommandLaunch {
    /// SHA-256 of the executable copy passed to Seatbelt.
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    pub fn executable_digest(&self) -> Option<[u8; 32]> {
        #[cfg(target_os = "macos")]
        {
            self.staged.as_ref().map(|staged| staged.digest)
        }
        #[cfg(target_os = "linux")]
        {
            Some(self.digest)
        }
    }
    /// Prepare a command with an explicitly mounted, canonical working directory.
    /// The caller must authorize the directory in the policy before invoking this.
    #[allow(clippy::too_many_arguments)]
    pub async fn prepare_with_cwd(
        policy: &SandboxPolicy,
        host: &HostPaths,
        command: CommandSpec,
        executable_identity: Identity,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
        cwd: Option<&Path>,
    ) -> Result<Self, SandboxError> {
        if let Some(cwd) = cwd
            && (!policy
                .read_paths
                .iter()
                .chain(&policy.write_paths)
                .any(|path| path == cwd)
                || !cwd.is_absolute()
                || std::fs::canonicalize(cwd).ok().as_deref() != Some(cwd)
                || !cwd.is_dir()
                || cwd.starts_with(&policy.working_dir)
                || (policy.working_dir.starts_with(cwd)
                    && policy.write_paths.iter().any(|path| path == cwd)))
        {
            return Err(SandboxError::PolicyBlocked(
                "invalid plugin command working directory grant",
            ));
        }
        let mut prepared = prepare_plugin_command_launch(
            policy,
            host,
            command,
            executable_identity,
            runner,
            cancel,
        )
        .await?;
        if let Some(cwd) = cwd {
            #[cfg(target_os = "macos")]
            {
                prepared.command.dir = Some(cwd.to_owned());
            }
            #[cfg(target_os = "linux")]
            {
                let position = prepared
                    .command
                    .args
                    .iter()
                    .position(|arg| arg == "--chdir")
                    .ok_or(SandboxError::PolicyBlocked(
                        "sandbox working directory is unavailable",
                    ))?;
                prepared.command.args[position + 1] = cwd
                    .to_str()
                    .ok_or(SandboxError::PolicyBlocked(
                        "sandbox working directory is not UTF-8",
                    ))?
                    .to_owned();
            }
        }
        Ok(prepared)
    }

    /// Revalidate bindings and launch with only explicitly permitted host environment.
    pub async fn run_with_command_environment(
        mut self,
        host_env: Vec<(String, String)>,
        output: Option<OutputCallback>,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<RunResult, ProcrunError> {
        if cancel.is_cancelled() {
            return Err(ProcrunError::Cancelled);
        }
        require_executable(&self.executable, self.executable_identity).map_err(|_| {
            ProcrunError::InvalidCommand("prepared plugin executable changed".into())
        })?;
        for (path, expected) in &self.bindings {
            if !path_info(path).is_ok_and(|info| same_binding(info, *expected)) {
                return Err(ProcrunError::InvalidCommand(
                    "prepared plugin sandbox binding changed".into(),
                ));
            }
        }
        inject_environment(&mut self.command, host_env)?;
        self.command.on_chunk = output;
        self.command.on_line = None;
        runner.run(self.command, cancel).await
    }
}

/// Pin the executable as descriptor 3 and retain it through Bubblewrap's exec.
#[cfg(target_os = "linux")]
pub(crate) fn pin_linux_executable(
    command: &mut CommandSpec,
    executable: &Path,
    identity: Identity,
) -> Result<[u8; 32], SandboxError> {
    use rustix::fs::{Mode, OFlags, open};
    use sha2::{Digest, Sha256};
    use std::{
        fs::File,
        io::{Read, Seek, SeekFrom},
        os::unix::fs::MetadataExt,
    };
    let blocked = || SandboxError::PolicyBlocked("cannot pin plugin executable");
    let fd = open(
        executable,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::empty(),
    )
    .map_err(|_| blocked())?;
    let mut file = File::from(fd);
    let metadata = file.metadata().map_err(|_| blocked())?;
    if !metadata.is_file()
        || metadata.dev() != identity.dev
        || metadata.ino() != identity.ino
        || metadata.mode() & 0o111 == 0
        || metadata.mode() & 0o6000 != 0
    {
        return Err(blocked());
    }
    let mut hasher = Sha256::new();
    let mut buffer = [0u8; 16384];
    loop {
        let n = file.read(&mut buffer).map_err(|_| blocked())?;
        if n == 0 {
            break;
        }
        hasher.update(&buffer[..n]);
    }
    file.seek(SeekFrom::Start(0)).map_err(|_| blocked())?;
    let separator = command
        .args
        .iter()
        .position(|arg| arg == "--")
        .ok_or_else(blocked)?;
    if command.args.get(separator + 1).is_none() {
        return Err(blocked());
    }
    for index in 0..separator {
        if matches!(
            command.args[index].as_str(),
            "--seccomp" | "--ro-bind-fd" | "--bind-fd"
        ) {
            let value = command.args.get_mut(index + 1).ok_or_else(blocked)?;
            let fd: usize = value.parse().map_err(|_| blocked())?;
            *value = fd.checked_add(1).ok_or_else(blocked)?.to_string();
        }
    }
    command.args[separator + 1] = "/proc/self/fd/3".into();
    command.extra_files.insert(0, file.into());
    Ok(hasher.finalize().into())
}

fn inject_environment(
    command: &mut CommandSpec,
    host_env: Vec<(String, String)>,
) -> Result<(), ProcrunError> {
    let mut names = BTreeSet::new();
    for (key, value) in &host_env {
        if !COMMAND_ENVIRONMENT.contains(&key.as_str())
            || !names.insert(key)
            || key.contains('\0')
            || value.contains('\0')
            || command.env.iter().any(|(existing, _)| existing == key)
        {
            return Err(ProcrunError::InvalidCommand(
                "invalid prepared plugin environment".into(),
            ));
        }
    }
    command.env.extend(host_env);
    Ok(())
}

#[cfg(target_os = "macos")]
/// Private executable copy retained until the launched process exits.
pub struct StagedExecutable {
    directory: PathBuf,
    root: PathBuf,
    digest: [u8; 32],
}

#[cfg(target_os = "macos")]
impl StagedExecutable {
    /// Copy an identity-checked executable into a private staging directory.
    pub fn create(path: &Path, identity: Identity, app_root: &Path) -> Result<Self, SandboxError> {
        use rustix::fs::{Mode, OFlags, open};
        use sha2::{Digest, Sha256};
        use std::{
            fs::{self, File, OpenOptions},
            io::{Read, Seek, SeekFrom},
            os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        };
        let fail = || SandboxError::PolicyBlocked("cannot stage plugin executable");
        let fd = open(
            path,
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
            Mode::empty(),
        )
        .map_err(|_| fail())?;
        let mut source = File::from(fd);
        let metadata = source.metadata().map_err(|_| fail())?;
        if !metadata.is_file()
            || metadata.dev() != identity.dev
            || metadata.ino() != identity.ino
            || metadata.mode() & 0o111 == 0
        {
            return Err(fail());
        }
        // Every launch denies writes to this entire root, including other
        // concurrent launches. The app root is outside plugin state grants.
        fs::create_dir_all(app_root).map_err(|_| fail())?;
        let app_root = fs::canonicalize(app_root).map_err(|_| fail())?;
        let root = app_root.join("plugin-executables");
        match fs::DirBuilder::new().mode(0o700).create(&root) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(_) => return Err(fail()),
        }
        let root_info = fs::symlink_metadata(&root).map_err(|_| fail())?;
        if !root_info.is_dir()
            || root_info.uid() != rustix::process::geteuid().as_raw()
            || root_info.mode() & 0o077 != 0
        {
            return Err(fail());
        }
        let mut random = [0u8; 16];
        getrandom::fill(&mut random).map_err(|_| fail())?;
        let name = random
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        let directory = root.join(format!(".plugin-exec-{name}"));
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&directory)
            .map_err(|_| fail())?;
        let result = (|| {
            let mut output = OpenOptions::new()
                .read(true)
                .write(true)
                .create_new(true)
                .mode(0o500)
                .open(directory.join("executable"))
                .map_err(|_| fail())?;
            std::io::copy(&mut source, &mut output).map_err(|_| fail())?;
            output
                .set_permissions(fs::Permissions::from_mode(0o500))
                .map_err(|_| fail())?;
            output.seek(SeekFrom::Start(0)).map_err(|_| fail())?;
            let mut hasher = Sha256::new();
            let mut buffer = [0u8; 16384];
            loop {
                let n = output.read(&mut buffer).map_err(|_| fail())?;
                if n == 0 {
                    break;
                }
                hasher.update(&buffer[..n]);
            }
            Ok(Self {
                directory: directory.clone(),
                root,
                digest: hasher.finalize().into(),
            })
        })();
        if result.is_err() {
            let _ = fs::remove_file(directory.join("executable"));
            let _ = fs::remove_dir(&directory);
        }
        result
    }

    /// Reserve the entire staging root from plugin grants and writes.
    pub fn protect_policy(
        &self,
        policy: &mut SandboxPolicy,
        host: &HostPaths,
        access: PluginRootAccess,
    ) -> Result<(), SandboxError> {
        let validated = validate_with_working_access(policy, host, access)?;
        if validated
            .read_paths()
            .iter()
            .chain(validated.write_paths())
            .any(|path| path.starts_with(&self.root) || self.root.starts_with(path))
        {
            return Err(SandboxError::PolicyBlocked(
                "plugin grant overlaps executable staging root",
            ));
        }
        policy.deny_write_paths.push(self.root.clone());
        Ok(())
    }

    /// Path of the private executable copy.
    pub fn path(&self) -> PathBuf {
        self.directory.join("executable")
    }

    /// SHA-256 of the private executable copy.
    pub fn digest(&self) -> [u8; 32] {
        self.digest
    }

    /// Root shared by staged copies and denied to every plugin for writes.
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// Private directory that must remain inaccessible to plugin writes.
    pub fn directory(&self) -> &Path {
        &self.directory
    }
}

#[cfg(target_os = "macos")]
impl Drop for StagedExecutable {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(self.directory.join("executable"));
        let _ = std::fs::remove_dir(&self.directory);
    }
}

#[cfg(all(test, target_os = "macos"))]
mod staging_tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{MetadataExt, PermissionsExt},
        process::Command,
    };

    #[test]
    fn swapped_source_does_not_change_staged_executable() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("plugin");
        fs::write(&source, b"#!/bin/sh\nprintf verified\n").unwrap();
        fs::set_permissions(&source, fs::Permissions::from_mode(0o700)).unwrap();
        let info = fs::metadata(&source).unwrap();
        let staged = StagedExecutable::create(
            &source,
            Identity {
                dev: info.dev(),
                ino: info.ino(),
            },
            temp.path(),
        )
        .unwrap();
        fs::rename(&source, temp.path().join("original")).unwrap();
        fs::write(&source, b"#!/bin/sh\nprintf swapped\n").unwrap();
        let executable = staged.directory.join("executable");
        assert_eq!(
            fs::metadata(&staged.directory)
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        assert_eq!(
            fs::metadata(&executable).unwrap().permissions().mode() & 0o777,
            0o500
        );
        let output = Command::new(executable)
            .env("HOME", temp.path())
            .env("NOKO_STATE_DIR", temp.path())
            .output()
            .unwrap();
        assert!(output.status.success());
        assert_eq!(output.stdout, b"verified");
    }
}

#[cfg(test)]
mod tests;

#[cfg(all(test, target_os = "linux"))]
mod linux_pin_tests {
    use super::*;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    #[test]
    fn pins_executable_and_shifts_bubblewrap_descriptors() {
        let temp = tempfile::tempdir().unwrap();
        let executable = temp.path().join("plugin");
        std::fs::write(&executable, b"executable").unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        let info = std::fs::metadata(&executable).unwrap();
        let mut command = CommandSpec::new("/usr/bin/bwrap");
        command.args = [
            "--seccomp",
            "3",
            "--ro-bind-fd",
            "4",
            "/read",
            "--bind-fd",
            "5",
            "/write",
            "--",
            "/original",
            "argument",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        pin_linux_executable(
            &mut command,
            &executable,
            Identity {
                dev: info.dev(),
                ino: info.ino(),
            },
        )
        .unwrap();
        assert_eq!(
            command.args,
            [
                "--seccomp",
                "4",
                "--ro-bind-fd",
                "5",
                "/read",
                "--bind-fd",
                "6",
                "/write",
                "--",
                "/proc/self/fd/3",
                "argument"
            ]
        );
        assert_eq!(command.extra_files.len(), 1);
    }
}
