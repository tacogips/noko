//! Bounded, no-follow reads with stable metadata checks.
use crate::error::TikTokError;
use std::{io::Read, path::Path};

pub const MAX_FILE: u64 = 65_536;
#[cfg(unix)]
pub fn read_private(path: &Path) -> Result<Vec<u8>, TikTokError> {
    use noko_fsafe::{FileInfo, FileKind, Identity, OwnerCheck, check_owner_policy};
    use rustix::fs::{Mode, OFlags, open};
    use std::os::unix::fs::MetadataExt;
    let fail = || TikTokError::InvalidConfiguration("unsafe or unreadable file".into());
    let fd = open(
        path,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|_| fail())?;
    let mut file = std::fs::File::from(fd);
    let before = file.metadata().map_err(|_| fail())?;
    let info = FileInfo {
        kind: if before.is_file() {
            FileKind::Regular
        } else {
            FileKind::Special
        },
        size: before.len(),
        mode: before.mode(),
        uid: before.uid(),
        nlink: before.nlink(),
        identity: Identity {
            dev: before.dev(),
            ino: before.ino(),
        },
    };
    check_owner_policy(
        &info,
        &OwnerCheck {
            want_dir: false,
            require_single_link: false,
            allowed_perm: Some(before.mode() & 0o777),
        },
        rustix::process::geteuid().as_raw(),
    )
    .map_err(|_| fail())?;
    if !before.is_file() || before.mode() & 0o022 != 0 || before.len() > MAX_FILE {
        return Err(fail());
    }
    let mut bytes = Vec::new();
    (&mut file)
        .take(MAX_FILE + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| fail())?;
    let after = file.metadata().map_err(|_| fail())?;
    if bytes.len() as u64 > MAX_FILE
        || before.dev() != after.dev()
        || before.ino() != after.ino()
        || before.len() != after.len()
        || before.mode() != after.mode()
        || before.uid() != after.uid()
        || before.mtime() != after.mtime()
        || before.mtime_nsec() != after.mtime_nsec()
        || before.ctime() != after.ctime()
        || before.ctime_nsec() != after.ctime_nsec()
    {
        return Err(fail());
    }
    Ok(bytes)
}
#[cfg(not(unix))]
pub fn read_private(_path: &Path) -> Result<Vec<u8>, TikTokError> {
    Err(TikTokError::InvalidConfiguration(
        "private file reads unavailable".into(),
    ))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[test]
    fn rejects_permissive_or_oversized_files() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("input");
        std::fs::write(&path, "{}").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o666)).unwrap();
        assert!(read_private(&path).is_err());
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::fs::write(&path, vec![0; MAX_FILE as usize + 1]).unwrap();
        assert!(read_private(&path).is_err());
    }
}
