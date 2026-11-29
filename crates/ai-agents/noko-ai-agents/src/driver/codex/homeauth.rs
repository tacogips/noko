//! Validated credential candidates and write-back decision rules.

use std::{
    io::{Read, Seek, SeekFrom},
    os::fd::OwnedFd,
};

use ring::digest::{SHA256, digest};
use zeroize::Zeroizing;

use super::home::validate_auth_file;
use crate::{core::CodexError, executor::AclProbe};

const MAX_AUTH_BYTES: u64 = 1_048_576;

/// A validated private credential candidate. Its bytes are cleared on drop.
pub struct AuthCandidate {
    bytes: Zeroizing<Vec<u8>>,
    pub digest: [u8; 32],
}

impl AuthCandidate {
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
}

/// Validate metadata and ACL before reading a bounded, nonempty JSON object.
pub fn read_candidate(fd: OwnedFd, probe: &dyn AclProbe) -> Result<AuthCandidate, CodexError> {
    validate_auth_file(&fd, probe, true)?;
    let mut data = Zeroizing::new(Vec::new());
    let mut file = std::fs::File::from(fd);
    file.seek(SeekFrom::Start(0))
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    file.take(MAX_AUTH_BYTES + 1)
        .read_to_end(&mut data)
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    if data.len() as u64 > MAX_AUTH_BYTES {
        return Err(CodexError::InvalidParams(
            "untrusted authentication source".into(),
        ));
    }
    let parsed: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    if !parsed.as_object().is_some_and(|object| !object.is_empty()) {
        return Err(CodexError::InvalidParams(
            "untrusted authentication source".into(),
        ));
    }
    let mut fingerprint = [0; 32];
    fingerprint.copy_from_slice(digest(&SHA256, &data).as_ref());
    Ok(AuthCandidate {
        bytes: data,
        digest: fingerprint,
    })
}

/// Action chosen after validating the source and, where needed, the live destination.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DigestDecision {
    NoWrite,
    Publish,
    ConfirmDurability,
    Conflict,
}

/// The unchanged candidate takes precedence even when the destination was refreshed.
pub fn decide_digest(baseline: [u8; 32], candidate: [u8; 32], live: [u8; 32]) -> DigestDecision {
    if candidate == baseline {
        DigestDecision::NoWrite
    } else if live == baseline {
        DigestDecision::Publish
    } else if live == candidate {
        DigestDecision::ConfirmDurability
    } else {
        DigestDecision::Conflict
    }
}

/// Fault-injection points for guarded authentication publication.
pub trait HomeAuthHooks: Send + Sync {
    /// Called after acquiring coordination locks and before rechecking their identities.
    fn after_lock_acquired(&self) -> std::io::Result<()> {
        Ok(())
    }
    /// Called before writing the staged publication file.
    fn before_publish(&self) -> std::io::Result<()> {
        Ok(())
    }
    /// Called before confirming destination durability.
    fn before_durability_confirmation(&self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Production hooks perform no injected failures.
pub struct NoopHomeAuthHooks;
impl HomeAuthHooks for NoopHomeAuthHooks {}

fn kept(home: &super::home::IsolatedHome, reason: crate::core::HomeKeptReason) -> CodexError {
    CodexError::HomeKept {
        dir: home.private_dir.clone(),
        reason,
    }
}

fn destination_matches(path: &std::path::Path, identity: (u64, u64), probe: &dyn AclProbe) -> bool {
    super::home::open_directory(path)
        .ok()
        .and_then(|fd| super::home::validate_private_directory(fd, probe).ok())
        == Some(identity)
}

fn open_private_file(dir: &OwnedFd, name: &str) -> Result<OwnedFd, rustix::io::Errno> {
    use rustix::fs::{self, Mode, OFlags};
    fs::openat(
        dir,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )
}

fn lock_file(dir: &OwnedFd, name: &str, probe: &dyn AclProbe) -> Result<OwnedFd, ()> {
    use rustix::fs::{self, AtFlags, Mode, OFlags};
    let fd = fs::openat(
        dir,
        name,
        OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|_| ())?;
    super::home::validate_auth_file(&fd, probe, true).map_err(|_| ())?;
    let stat = fs::fstat(&fd).map_err(|_| ())?;
    let path = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| ())?;
    if stat.st_dev != path.st_dev || stat.st_ino != path.st_ino {
        return Err(());
    }
    Ok(fd)
}

fn vendor_lock(dir: &OwnedFd, path: &str, probe: &dyn AclProbe) -> Result<OwnedFd, ()> {
    use rustix::fs::{self, Mode, OFlags};
    use std::path::{Component, Path};
    let mut components = Path::new(path).components().peekable();
    let mut parent = rustix::io::dup(dir).map_err(|_| ())?;
    let mut leaf = None;
    while let Some(component) = components.next() {
        let Component::Normal(name) = component else {
            return Err(());
        };
        if components.peek().is_none() {
            leaf = Some(name.to_str().ok_or(())?);
        } else {
            parent = fs::openat(
                &parent,
                name,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| ())?;
        }
    }
    let leaf = leaf.ok_or(())?;
    if path == ".noko-auth.lock" {
        return Err(());
    }
    lock_file(&parent, leaf, probe)
}

fn same_file(a: &OwnedFd, b: &OwnedFd) -> bool {
    matches!((rustix::fs::fstat(a), rustix::fs::fstat(b)), (Ok(a), Ok(b)) if (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino))
}

fn canonical_lock(
    dir: &OwnedFd,
    baseline: &super::home::AuthBaseline,
    probe: &dyn AclProbe,
) -> Result<OwnedFd, ()> {
    use rustix::fs::{self, AtFlags, Mode, OFlags, RenameFlags};
    if let Ok(fd) = lock_file(dir, ".noko-auth.lock", probe) {
        return Ok(fd);
    }
    let temp = format!(".noko-lock-{}.tmp", uuid::Uuid::new_v4().simple());
    let fd = fs::openat(
        dir,
        temp.as_str(),
        OFlags::RDWR | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::from_raw_mode(0o600),
    )
    .map_err(|_| ())?;
    let result = (|| {
        fs::fchmod(&fd, Mode::from_raw_mode(0o600)).map_err(|_| ())?;
        super::home::validate_auth_file(&fd, probe, true).map_err(|_| ())?;
        if !destination_matches(
            &baseline.user_home_path,
            baseline.staged_user_home_identity,
            probe,
        ) {
            return Err(());
        }
        match fs::renameat_with(
            dir,
            temp.as_str(),
            dir,
            ".noko-auth.lock",
            RenameFlags::NOREPLACE,
        ) {
            Ok(()) => fs::fsync(dir).map_err(|_| ())?,
            Err(rustix::io::Errno::EXIST) => {}
            Err(_) => return Err(()),
        }
        lock_file(dir, ".noko-auth.lock", probe)
    })();
    let _ = fs::unlinkat(dir, temp.as_str(), AtFlags::empty());
    result
}

async fn acquire_lock(
    fd: OwnedFd,
    clock: &dyn noko_clock::Clock,
) -> Result<noko_flock::LockFile, ()> {
    use std::time::Duration;
    let lock = noko_flock::LockFile::from_file(std::fs::File::from(fd));
    let cancel = tokio_util::sync::CancellationToken::new();
    tokio::select! {
        result = lock.lock_async(noko_flock::LockMode::Exclusive, Duration::from_millis(20), cancel) => result.map_err(|_| ())?,
        _ = clock.sleep(Duration::from_secs(5)) => return Err(()),
    }
    Ok(lock)
}

fn clear_directory(dir: &OwnedFd) -> Result<(), ()> {
    use rustix::fs::{self, AtFlags, Dir, FileType, Mode, OFlags};
    let entries = Dir::read_from(dir).map_err(|_| ())?;
    for entry in entries {
        let entry = entry.map_err(|_| ())?;
        let name = entry.file_name();
        if name.to_bytes() == b"." || name.to_bytes() == b".." {
            continue;
        }
        let info = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| ())?;
        if FileType::from_raw_mode(info.st_mode) == FileType::Directory {
            let child = fs::openat(
                dir,
                name,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| ())?;
            let pinned = fs::fstat(&child).map_err(|_| ())?;
            if (pinned.st_dev, pinned.st_ino) != (info.st_dev, info.st_ino) {
                return Err(());
            }
            clear_directory(&child)?;
            let current = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| ())?;
            if (current.st_dev, current.st_ino) != (pinned.st_dev, pinned.st_ino) {
                return Err(());
            }
            fs::unlinkat(dir, name, AtFlags::REMOVEDIR).map_err(|_| ())?;
        } else {
            fs::unlinkat(dir, name, AtFlags::empty()).map_err(|_| ())?;
        }
    }
    Ok(())
}

fn teardown(home: &super::home::IsolatedHome, dir: &OwnedFd) -> Result<(), ()> {
    use rustix::fs::{self, AtFlags};
    for name in &home.linked_entries {
        match fs::unlinkat(dir, name.as_str(), AtFlags::empty()) {
            Ok(()) | Err(rustix::io::Errno::NOENT) => {}
            Err(_) => return Err(()),
        }
    }
    clear_directory(dir)?;
    let container_path = home.private_dir.parent().ok_or(())?;
    let container = super::home::open_directory(container_path).map_err(|_| ())?;
    let child_name = home.private_dir.file_name().ok_or(())?;
    let pinned = fs::fstat(dir).map_err(|_| ())?;
    let current = fs::statat(&container, child_name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| ())?;
    if (pinned.st_dev, pinned.st_ino) != (current.st_dev, current.st_ino) {
        return Err(());
    }
    fs::unlinkat(&container, child_name, AtFlags::REMOVEDIR).map_err(|_| ())?;
    remove_container(container_path, &container)
}

fn remove_container(container_path: &std::path::Path, container: &OwnedFd) -> Result<(), ()> {
    use rustix::fs::{self, AtFlags};
    let parent = super::home::open_directory(container_path.parent().ok_or(())?).map_err(|_| ())?;
    let container_name = container_path.file_name().ok_or(())?;
    let pinned = fs::fstat(container).map_err(|_| ())?;
    let current = fs::statat(&parent, container_name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| ())?;
    if (pinned.st_dev, pinned.st_ino) != (current.st_dev, current.st_ino) {
        return Err(());
    }
    fs::unlinkat(&parent, container_name, AtFlags::REMOVEDIR).map_err(|_| ())?;
    Ok(())
}

/// Close an isolated home, preserving it on any untrusted or undurable write-back.
pub async fn close_home(
    home: &mut super::home::IsolatedHome,
    probe: &dyn AclProbe,
    hooks: &dyn HomeAuthHooks,
    clock: &dyn noko_clock::Clock,
) -> Result<(), CodexError> {
    use crate::core::{AuthCoordinationPolicy, HomeKeptReason as R};
    use rustix::fs::{self, AtFlags, Mode, OFlags};
    use std::io::Write;
    let private = match super::home::open_directory(&home.private_dir) {
        Ok(fd) => fd,
        Err(_) => {
            let container_path = home
                .private_dir
                .parent()
                .ok_or_else(|| kept(home, R::WriteFailed))?;
            let parent_path = container_path
                .parent()
                .ok_or_else(|| kept(home, R::WriteFailed))?;
            let parent =
                super::home::open_directory(parent_path).map_err(|_| kept(home, R::WriteFailed))?;
            let container_name = container_path
                .file_name()
                .ok_or_else(|| kept(home, R::WriteFailed))?;
            match fs::statat(&parent, container_name, AtFlags::SYMLINK_NOFOLLOW) {
                Err(rustix::io::Errno::NOENT) => return Ok(()),
                Err(_) => return Err(kept(home, R::WriteFailed)),
                Ok(_) => {}
            }
            let container = super::home::open_directory(container_path)
                .map_err(|_| kept(home, R::WriteFailed))?;
            super::home::validate_private_directory(&container, probe)
                .map_err(|_| kept(home, R::WriteFailed))?;
            let child = home
                .private_dir
                .file_name()
                .ok_or_else(|| kept(home, R::WriteFailed))?;
            if !matches!(
                fs::statat(&container, child, AtFlags::SYMLINK_NOFOLLOW),
                Err(rustix::io::Errno::NOENT)
            ) {
                return Err(kept(home, R::UntrustedSource));
            }
            return remove_container(container_path, &container)
                .map_err(|_| kept(home, R::WriteFailed));
        }
    };
    super::home::validate_private_directory(&private, probe)
        .map_err(|_| kept(home, R::UntrustedSource))?;
    let candidate = match (&home.baseline, open_private_file(&private, "auth.json")) {
        (None, _) | (_, Err(rustix::io::Errno::NOENT)) => None,
        (Some(_), Ok(fd)) => {
            Some(read_candidate(fd, probe).map_err(|_| kept(home, R::UntrustedSource))?)
        }
        (_, Err(_)) => return Err(kept(home, R::UntrustedSource)),
    };
    if let (Some(baseline), Some(candidate)) = (&home.baseline, candidate)
        && candidate.digest != baseline.baseline_digest
    {
        if home.coordination == AuthCoordinationPolicy::SharedWriterUnverified {
            return Err(kept(home, R::CoordinationUnavailable));
        }
        let dest = super::home::open_directory(&baseline.user_home_path)
            .map_err(|_| kept(home, R::WriteFailed))?;
        if super::home::validate_private_directory(&dest, probe).ok()
            != Some(baseline.staged_user_home_identity)
        {
            return Err(kept(home, R::WriteFailed));
        }
        let fd = canonical_lock(&dest, baseline, probe).map_err(|_| kept(home, R::LockFailed))?;
        let canonical_pinned = rustix::io::dup(&fd).map_err(|_| kept(home, R::LockFailed))?;
        let mut locks = vec![(".noko-auth.lock".to_owned(), fd)];
        if let AuthCoordinationPolicy::VerifiedVendorLock { lock_rel_path } = &home.coordination {
            locks.push((
                lock_rel_path.clone(),
                vendor_lock(&dest, lock_rel_path, probe).map_err(|_| kept(home, R::LockFailed))?,
            ));
        }
        let vendor_pinned = if let AuthCoordinationPolicy::VerifiedVendorLock { lock_rel_path } =
            &home.coordination
        {
            let fd = locks
                .iter()
                .find(|(name, _)| name == lock_rel_path)
                .ok_or_else(|| kept(home, R::LockFailed))?;
            Some(rustix::io::dup(&fd.1).map_err(|_| kept(home, R::LockFailed))?)
        } else {
            None
        };
        locks.sort_by(|a, b| a.0.cmp(&b.0));
        let mut held = Vec::new();
        for (_, fd) in locks {
            held.push(
                acquire_lock(fd, clock)
                    .await
                    .map_err(|_| kept(home, R::LockFailed))?,
            );
        }
        hooks
            .after_lock_acquired()
            .map_err(|_| kept(home, R::LockFailed))?;
        let current_canonical =
            lock_file(&dest, ".noko-auth.lock", probe).map_err(|_| kept(home, R::LockFailed))?;
        if !same_file(&canonical_pinned, &current_canonical) {
            return Err(kept(home, R::LockFailed));
        }
        if let (AuthCoordinationPolicy::VerifiedVendorLock { lock_rel_path }, Some(pinned)) =
            (&home.coordination, vendor_pinned)
        {
            let live_vendor =
                vendor_lock(&dest, lock_rel_path, probe).map_err(|_| kept(home, R::LockFailed))?;
            if !same_file(&pinned, &live_vendor) {
                return Err(kept(home, R::LockFailed));
            }
        }
        let live = open_private_file(&dest, "auth.json").map_err(|_| kept(home, R::WriteFailed))?;
        let live_copy = rustix::io::dup(&live).map_err(|_| kept(home, R::WriteFailed))?;
        let live_digest = read_candidate(live_copy, probe)
            .map_err(|_| kept(home, R::WriteFailed))?
            .digest;
        match decide_digest(baseline.baseline_digest, candidate.digest, live_digest) {
            DigestDecision::Conflict => return Err(kept(home, R::DestinationConflict)),
            DigestDecision::ConfirmDurability => {
                if !destination_matches(
                    &baseline.user_home_path,
                    baseline.staged_user_home_identity,
                    probe,
                ) {
                    return Err(kept(home, R::WriteFailed));
                }
                hooks
                    .before_durability_confirmation()
                    .and_then(|()| fs::fsync(&live).map_err(Into::into))
                    .and_then(|()| fs::fsync(&dest).map_err(Into::into))
                    .map_err(|_| kept(home, R::DurabilityUnconfirmed))?;
            }
            DigestDecision::Publish => {
                let temp = format!(".noko-auth-{}.tmp", uuid::Uuid::new_v4().simple());
                let result = (|| {
                    hooks.before_publish().map_err(|_| ())?;
                    let fd = fs::openat(
                        &dest,
                        temp.as_str(),
                        OFlags::WRONLY
                            | OFlags::CREATE
                            | OFlags::EXCL
                            | OFlags::NOFOLLOW
                            | OFlags::CLOEXEC,
                        Mode::from_raw_mode(0o600),
                    )
                    .map_err(|_| ())?;
                    fs::fchmod(&fd, Mode::from_raw_mode(0o600)).map_err(|_| ())?;
                    super::home::validate_auth_file(&fd, probe, true).map_err(|_| ())?;
                    let mut file = std::fs::File::from(fd);
                    file.write_all(candidate.bytes()).map_err(|_| ())?;
                    file.sync_all().map_err(|_| ())?;
                    if !destination_matches(
                        &baseline.user_home_path,
                        baseline.staged_user_home_identity,
                        probe,
                    ) {
                        return Err(());
                    }
                    fs::renameat(&dest, temp.as_str(), &dest, "auth.json").map_err(|_| ())?;
                    Ok(())
                })();
                if result.is_err() {
                    let _ = fs::unlinkat(&dest, temp.as_str(), AtFlags::empty());
                    return Err(kept(home, R::WriteFailed));
                }
                hooks
                    .before_durability_confirmation()
                    .and_then(|()| fs::fsync(&dest).map_err(Into::into))
                    .map_err(|_| kept(home, R::DurabilityUnconfirmed))?;
            }
            DigestDecision::NoWrite => unreachable!(),
        }
        drop(held);
    }
    teardown(home, &private).map_err(|_| kept(home, R::WriteFailed))
}
