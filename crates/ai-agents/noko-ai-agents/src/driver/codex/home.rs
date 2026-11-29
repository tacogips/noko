//! Descriptor checks used by isolated Codex home provisioning.

use std::{os::fd::AsFd, path::PathBuf};

use rustix::fs::{self, FileType};

use crate::{
    core::{AuthCoordinationPolicy, CodexError},
    executor::AclProbe,
};

/// Whether an absent shared authentication file is an error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthMode {
    Required,
    Optional,
}

/// Fingerprint and destination identity captured when staging credentials.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthBaseline {
    pub user_home_path: PathBuf,
    pub staged_user_home_identity: (u64, u64),
    pub baseline_digest: [u8; 32],
}

/// Isolated home metadata needed to coordinate cleanup.
#[derive(Debug)]
pub struct IsolatedHome {
    pub private_dir: PathBuf,
    pub linked_entries: Vec<String>,
    pub baseline: Option<AuthBaseline>,
    pub coordination: AuthCoordinationPolicy,
}

fn refused() -> CodexError {
    CodexError::InvalidParams("untrusted authentication storage".into())
}

/// Check a pinned staging parent before creating an entry under it.
pub fn validate_staging_parent(fd: impl AsFd, probe: &dyn AclProbe) -> Result<(), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o022 != 0
        || !matches!(probe.staging_parent_acl_safe(fd.as_fd()), Ok(true))
    {
        return Err(refused());
    }
    Ok(())
}

/// Validate a pinned credential directory and return its device and inode.
pub fn validate_private_directory(
    fd: impl AsFd,
    probe: &dyn AclProbe,
) -> Result<(u64, u64), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o077 != 0
        || !matches!(probe.has_extended_acl(fd.as_fd()), Ok(false))
    {
        return Err(refused());
    }
    Ok((stat.st_dev as u64, stat.st_ino))
}

/// Validate a pinned authentication file before any secret bytes are read.
pub fn validate_auth_file(
    fd: impl AsFd,
    probe: &dyn AclProbe,
    single_link: bool,
) -> Result<(), CodexError> {
    let stat = fs::fstat(&fd).map_err(|_| refused())?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || stat.st_uid != rustix::process::geteuid().as_raw()
        || stat.st_mode & 0o077 != 0
        || stat.st_size < 0
        || stat.st_size as u64 > 1_048_576
        || (single_link && stat.st_nlink != 1)
        || !matches!(probe.has_extended_acl(fd.as_fd()), Ok(false))
    {
        return Err(refused());
    }
    Ok(())
}

pub(super) fn open_directory(path: &std::path::Path) -> Result<std::os::fd::OwnedFd, CodexError> {
    use rustix::fs::{AtFlags, Mode, OFlags};
    use std::path::{Component, PathBuf};
    if !path.is_absolute() {
        return Err(refused());
    }
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let mut fd = fs::open("/", flags, Mode::empty()).map_err(|_| refused())?;
    let mut current = PathBuf::from("/");
    for part in path.components() {
        match part {
            Component::RootDir => {}
            Component::Normal(name) => {
                current.push(name);
                let stat =
                    fs::statat(&fd, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| refused())?;
                let allowed_alias = cfg!(target_os = "macos")
                    && (current == std::path::Path::new("/tmp")
                        || current == std::path::Path::new("/var"))
                    && FileType::from_raw_mode(stat.st_mode) == FileType::Symlink
                    && stat.st_uid == 0
                    && fs::fstat(&fd).is_ok_and(|s| s.st_uid == 0 && s.st_mode & 0o022 == 0);
                let next_flags = if allowed_alias {
                    flags - OFlags::NOFOLLOW
                } else {
                    flags
                };
                fd = fs::openat(&fd, name, next_flags, Mode::empty()).map_err(|_| refused())?;
            }
            _ => return Err(refused()),
        }
    }
    Ok(fd)
}

fn open_created_directory(
    parent: &std::os::fd::OwnedFd,
    name: &str,
) -> Result<std::os::fd::OwnedFd, CodexError> {
    use rustix::fs::{AtFlags, Mode, OFlags};
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let open = || fs::openat(parent, name, flags, Mode::empty());
    let fd = match open() {
        Ok(fd) => fd,
        Err(_) => {
            fs::chmodat(
                parent,
                name,
                Mode::from_raw_mode(0o700),
                AtFlags::SYMLINK_NOFOLLOW,
            )
            .map_err(|_| refused())?;
            open().map_err(|_| refused())?
        }
    };
    fs::fchmod(&fd, Mode::from_raw_mode(0o700)).map_err(|_| refused())?;
    Ok(fd)
}

/// Create an isolated home with a private authentication copy.
pub fn provision(
    env: &crate::core::EnvMap,
    mode: AuthMode,
    ephemeral: bool,
    coordination: AuthCoordinationPolicy,
    probe: std::sync::Arc<dyn AclProbe>,
) -> Result<IsolatedHome, CodexError> {
    use rustix::fs::{AtFlags, Mode, OFlags};
    use std::io::Write;

    let home = env.get("HOME").map(PathBuf::from).ok_or_else(refused)?;
    let user_home = env
        .get("CODEX_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".codex"));
    let parent = open_directory(&home).map_err(|_| refused())?;
    validate_staging_parent(&parent, probe.as_ref())?;
    let user = match open_directory(&user_home) {
        Ok(fd) => {
            validate_private_directory(&fd, probe.as_ref())?;
            Some(fd)
        }
        Err(_) => {
            let missing = user_home
                .parent()
                .and_then(|p| open_directory(p).ok())
                .zip(user_home.file_name())
                .is_some_and(|(parent, name)| {
                    matches!(
                        fs::statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW),
                        Err(rustix::io::Errno::NOENT)
                    )
                });
            if !missing {
                return Err(refused());
            }
            if mode == AuthMode::Required {
                return Err(CodexError::AuthFileNotFound(user_home.join("auth.json")));
            }
            None
        }
    };
    let container_name = format!(".noko-codex-container-{}", uuid::Uuid::new_v4().simple());
    let container_path = home.join(&container_name);
    fs::mkdirat(&parent, container_name.as_str(), Mode::from_raw_mode(0o700))
        .map_err(|_| refused())?;
    let kept = || CodexError::HomeKept {
        dir: container_path.clone(),
        reason: crate::core::HomeKeptReason::WriteFailed,
    };
    let container = open_created_directory(&parent, container_name.as_str()).map_err(|_| kept())?;
    let container_id =
        validate_private_directory(&container, probe.as_ref()).map_err(|_| kept())?;
    validate_staging_parent(&container, probe.as_ref()).map_err(|_| kept())?;
    let private_name = format!("noko-codex-home-{}", uuid::Uuid::new_v4().simple());
    fs::mkdirat(
        &container,
        private_name.as_str(),
        Mode::from_raw_mode(0o700),
    )
    .map_err(|_| kept())?;
    let private_dir = container_path.join(&private_name);
    let private = open_created_directory(&container, private_name.as_str()).map_err(|_| kept())?;
    let private_id = validate_private_directory(&private, probe.as_ref()).map_err(|_| kept())?;
    let mut links = Vec::new();
    let result = (|| {
        if !ephemeral && let Some(fd) = &user {
            match fs::statat(fd, "sessions", AtFlags::SYMLINK_NOFOLLOW) {
                Err(rustix::io::Errno::NOENT) => {
                    validate_staging_parent(fd, probe.as_ref())?;
                    fs::mkdirat(fd, "sessions", Mode::from_raw_mode(0o700))
                        .map_err(|_| refused())?;
                    let _sessions = open_created_directory(fd, "sessions")?;
                }
                Err(_) => return Err(refused()),
                Ok(_) => {}
            }
            for (name, kind) in [
                ("sessions", FileType::Directory),
                ("session_index.jsonl", FileType::RegularFile),
                ("thread-writer-locks", FileType::Directory),
            ] {
                match fs::statat(fd, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Ok(s) if FileType::from_raw_mode(s.st_mode) == kind => {
                        fs::symlinkat(user_home.join(name), &private, name)
                            .map_err(|_| refused())?;
                        links.push(name.to_owned());
                    }
                    Err(rustix::io::Errno::NOENT) if name != "sessions" => {}
                    _ => return Err(refused()),
                }
            }
        }
        let Some(fd) = &user else {
            return Ok(None);
        };
        let auth = match fs::openat(
            fd,
            "auth.json",
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        ) {
            Ok(auth) => auth,
            Err(rustix::io::Errno::NOENT) if mode == AuthMode::Optional => return Ok(None),
            Err(rustix::io::Errno::NOENT) => {
                return Err(CodexError::AuthFileNotFound(user_home.join("auth.json")));
            }
            Err(_) => return Err(refused()),
        };
        let identity = validate_private_directory(fd, probe.as_ref())?;
        let candidate = super::homeauth::read_candidate(auth, probe.as_ref())?;
        let temp = ".noko-auth-stage";
        let temp_fd = fs::openat(
            &private,
            temp,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )
        .map_err(|_| refused())?;
        fs::fchmod(&temp_fd, Mode::from_raw_mode(0o600)).map_err(|_| refused())?;
        validate_auth_file(&temp_fd, probe.as_ref(), true)?;
        let mut file = std::fs::File::from(temp_fd);
        file.write_all(candidate.bytes()).map_err(|_| refused())?;
        file.sync_all().map_err(|_| refused())?;
        fs::renameat(&private, temp, &private, "auth.json").map_err(|_| refused())?;
        fs::fsync(&private).map_err(|_| refused())?;
        Ok(Some(AuthBaseline {
            user_home_path: user_home.clone(),
            staged_user_home_identity: identity,
            baseline_digest: candidate.digest,
        }))
    })();
    let result = result.and_then(|baseline| {
        let identity_matches = |path: &std::path::Path, pinned: &std::os::fd::OwnedFd| {
            let Ok(live) = open_directory(path) else {
                return false;
            };
            let (Ok(a), Ok(b)) = (fs::fstat(pinned), fs::fstat(&live)) else {
                return false;
            };
            (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)
        };
        if !identity_matches(&home, &parent)
            || user
                .as_ref()
                .is_some_and(|fd| !identity_matches(&user_home, fd))
        {
            return Err(refused());
        }
        Ok(baseline)
    });
    match result {
        Ok(baseline) => Ok(IsolatedHome {
            private_dir,
            linked_entries: links,
            baseline,
            coordination,
        }),
        Err(error) => {
            let cleanup = (|| {
                for name in links
                    .iter()
                    .map(String::as_str)
                    .chain([".noko-auth-stage", "auth.json"])
                {
                    match fs::unlinkat(&private, name, AtFlags::empty()) {
                        Ok(()) | Err(rustix::io::Errno::NOENT) => {}
                        Err(_) => return Err(()),
                    }
                }
                let current =
                    fs::statat(&container, private_name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                        .map_err(|_| ())?;
                if (current.st_dev as u64, current.st_ino) != private_id {
                    return Err(());
                }
                fs::unlinkat(&container, private_name.as_str(), AtFlags::REMOVEDIR)
                    .map_err(|_| ())?;
                let current =
                    fs::statat(&parent, container_name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                        .map_err(|_| ())?;
                if (current.st_dev as u64, current.st_ino) != container_id {
                    return Err(());
                }
                fs::unlinkat(&parent, container_name.as_str(), AtFlags::REMOVEDIR)
                    .map_err(|_| ())?;
                Ok(())
            })();
            if cleanup.is_err() {
                Err(kept())
            } else {
                Err(error)
            }
        }
    }
}
