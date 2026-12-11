use super::{
    AppleAdmissionError as Error, AppleCliConfig, AppleContainerAdmission, VerifiedAppleCli,
};
use noko_procrun::{CommandSpec, ProcessRunner};
use rustix::fs::{Mode, OFlags, open, openat};
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Component, Path},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(PartialEq, Eq)]
struct DirectoryIdentity {
    dev: u64,
    ino: u64,
    uid: u32,
    gid: u32,
    mode: u32,
}
#[derive(PartialEq, Eq)]
pub(super) struct Identity {
    directories: Vec<DirectoryIdentity>,
    file: (u64, u64, u32, u32, u32, u64, i64, i64, i64, i64),
    hash: [u8; 32],
}
fn directory(file: &File, admin: bool) -> Result<DirectoryIdentity, Error> {
    let m = file.metadata().map_err(|_| Error::AncestorWritable)?;
    if !m.is_dir()
        || !directory_owner_mode(
            m.uid(),
            m.gid(),
            m.mode(),
            noko_fsafe::current_euid(),
            admin,
        )
        || !noko_fsafe::staging_parent_acl_safe(file).map_err(|_| Error::AncestorWritable)?
    {
        return Err(Error::AncestorWritable);
    }
    Ok(DirectoryIdentity {
        dev: m.dev(),
        ino: m.ino(),
        uid: m.uid(),
        gid: m.gid(),
        mode: m.mode(),
    })
}

pub(super) fn directory_owner_mode(
    uid: u32,
    gid: u32,
    mode: u32,
    current_uid: u32,
    admin: bool,
) -> bool {
    (uid == 0 || uid == current_uid)
        && mode & 0o002 == 0
        && (mode & 0o020 == 0 || (admin && (gid == 0 || gid == 80)))
}
fn identity(path: &Path, admin: bool) -> Result<Identity, Error> {
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let mut parent = File::from(open("/", flags, Mode::empty()).map_err(|_| Error::CliPath)?);
    let mut directories = vec![directory(&parent, admin)?];
    let dir = path.parent().ok_or(Error::CliLayout)?;
    for component in dir.components() {
        if let Component::Normal(name) = component {
            parent = File::from(
                openat(&parent, name, flags, Mode::empty()).map_err(|_| Error::AncestorWritable)?,
            );
            directories.push(directory(&parent, admin)?);
        } else if component != Component::RootDir {
            return Err(Error::CliPath);
        }
    }
    let plugins = File::from(
        openat(&parent, "container-plugins", flags, Mode::empty()).map_err(|_| Error::CliLayout)?,
    );
    directories.push(directory(&plugins, admin)?);
    let mut file = File::from(
        openat(
            &parent,
            "container",
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|_| Error::CliPath)?,
    );
    let m = file.metadata().map_err(|_| Error::CliPath)?;
    if !m.is_file() || (m.uid() != 0 && m.uid() != noko_fsafe::current_euid()) {
        return Err(Error::CliOwner);
    }
    if m.mode() & 0o6022 != 0
        || m.mode() & 0o111 == 0
        || m.nlink() != 1
        || m.len() > 512 * 1024 * 1024
        || noko_fsafe::has_extended_acl(&file).map_err(|_| Error::CliWritable)?
    {
        return Err(Error::CliWritable);
    }
    let mut magic = [0; 4];
    file.read_exact(&mut magic)
        .map_err(|_| Error::CliNotMachO)?;
    if !matches!(
        magic,
        [0xfe, 0xed, 0xfa, 0xcf]
            | [0xcf, 0xfa, 0xed, 0xfe]
            | [0xca, 0xfe, 0xba, 0xbe]
            | [0xbe, 0xba, 0xfe, 0xca]
    ) {
        return Err(Error::CliNotMachO);
    }
    let mut hash = Sha256::new();
    hash.update(magic);
    let mut buffer = [0; 65536];
    loop {
        let n = file.read(&mut buffer).map_err(|_| Error::CliPath)?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    let after = file.metadata().map_err(|_| Error::CliPath)?;
    let fields = |m: &std::fs::Metadata| {
        (
            m.dev(),
            m.ino(),
            m.uid(),
            m.gid(),
            m.mode(),
            m.len(),
            m.mtime(),
            m.mtime_nsec(),
            m.ctime(),
            m.ctime_nsec(),
        )
    };
    if fields(&m) != fields(&after) {
        return Err(Error::CliPath);
    }
    Ok(Identity {
        directories,
        file: fields(&m),
        hash: hash.finalize().into(),
    })
}
pub(super) fn version_line(bytes: &[u8]) -> Option<&str> {
    let s = std::str::from_utf8(bytes)
        .ok()?
        .strip_suffix('\n')
        .unwrap_or(std::str::from_utf8(bytes).ok()?);
    let s = s.strip_prefix("container CLI version ")?;
    let (version, build) = s.split_once(" (build: ")?;
    let build = build.strip_suffix(')')?;
    if build.contains([')', '\n', '\r']) {
        return None;
    }
    let pieces: Vec<_> = version.split('.').collect();
    (pieces.len() == 3
        && pieces
            .iter()
            .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit())))
    .then_some(version)
}
impl AppleContainerAdmission {
    /// Verify an executable and its installation without granting custody.
    pub async fn verify_cli(
        config: &AppleCliConfig,
        runner: &dyn ProcessRunner,
        cancel: CancellationToken,
    ) -> Result<VerifiedAppleCli, Error> {
        let input = config.cli_path.to_str().ok_or(Error::CliPath)?;
        if !config.cli_path.is_absolute() || input.chars().any(|c| c == ',' || c.is_control()) {
            return Err(Error::CliPath);
        }
        let path = config.cli_path.canonicalize().map_err(|_| Error::CliPath)?;
        if path
            .to_str()
            .is_none_or(|p| p.chars().any(|c| c == ',' || c.is_control()))
        {
            return Err(Error::CliPath);
        }
        if path.file_name().and_then(|s| s.to_str()) != Some("container")
            || path
                .parent()
                .and_then(Path::file_name)
                .and_then(|s| s.to_str())
                != Some("libexec")
        {
            return Err(Error::CliLayout);
        }
        let install_root = path
            .parent()
            .and_then(Path::parent)
            .ok_or(Error::CliLayout)?
            .to_path_buf();
        let before = identity(&path, config.trust_admin_group)?;
        let mut spec = CommandSpec::new(&path);
        spec.args.push("--version".into());
        spec.inherit_env = false;
        spec.env.push((
            "CONTAINER_INSTALL_ROOT".into(),
            install_root.to_str().ok_or(Error::CliPath)?.into(),
        ));
        spec.output_limit = Some(4096);
        spec.deadline = Some((std::time::SystemTime::now() + Duration::from_secs(10)).into());
        let result = runner.run(spec, cancel).await.map_err(Error::Process)?;
        if result.exit_code != 0 || result.signaled || result.truncated {
            return Err(Error::VersionProbe);
        }
        let version = version_line(&result.stdout).ok_or(Error::VersionProbe)?;
        if !config.allowed_versions.iter().any(|v| v == version) {
            return Err(Error::VersionNotAllowed);
        }
        if before != identity(&path, config.trust_admin_group)? {
            return Err(Error::CliPath);
        }
        Ok(VerifiedAppleCli {
            cli_path: path,
            install_root,
            version: version.into(),
            identity: before,
            trust_admin_group: config.trust_admin_group,
        })
    }
}

impl VerifiedAppleCli {
    pub(super) fn sha256(&self) -> String {
        self.identity
            .hash
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }
    /// Recheck the admitted installation immediately before a CLI invocation.
    #[allow(dead_code)]
    pub(crate) fn rebind(&self) -> Result<(), crate::SandboxError> {
        match identity(&self.cli_path, self.trust_admin_group) {
            Ok(current) if current == self.identity => Ok(()),
            _ => Err(crate::SandboxError::PolicyBlocked(
                "Apple Container CLI changed since admission",
            )),
        }
    }

    /// Build a CLI command with its installation root as the only environment.
    #[allow(dead_code)]
    pub(crate) fn command(&self, args: Vec<String>) -> CommandSpec {
        let mut spec = CommandSpec::new(&self.cli_path);
        spec.args = args;
        spec.inherit_env = false;
        spec.env.push((
            "CONTAINER_INSTALL_ROOT".into(),
            self.install_root.to_string_lossy().into_owned(),
        ));
        spec
    }
}
