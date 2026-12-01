//! Bounded, reusable advisory lock shards for cooperating launchd owners.
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{OwnerCheck, Root, check_owner_policy, current_euid};
use sha2::{Digest, Sha256};
use std::fs;
use std::io;
use std::os::unix::fs::DirBuilderExt;
use std::path::Path;

use super::{AppleSubprocessError, Result};

pub(super) fn acquire(dir: &Path, domain: &str, label: &str) -> Result<LockFile> {
    match fs::DirBuilder::new().mode(0o700).create(dir) {
        Ok(()) => (),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
        Err(e) => return Err(e.into()),
    }
    // macOS /tmp is a symlink; resolve only its parent, never the authority directory.
    let parent = dir
        .parent()
        .ok_or(AppleSubprocessError::Operation)?
        .canonicalize()?;
    let path = parent.join(dir.file_name().ok_or(AppleSubprocessError::Operation)?);
    let root = Root::open(&path, true, None).map_err(|_| AppleSubprocessError::Operation)?;
    let directory = root
        .stat_at("")
        .map_err(|_| AppleSubprocessError::Operation)?;
    check_owner_policy(
        &directory.info,
        &OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        current_euid(),
    )
    .map_err(|_| AppleSubprocessError::Operation)?;

    if root
        .has_extended_acl()
        .map_err(|_| AppleSubprocessError::Operation)?
    {
        return Err(AppleSubprocessError::Operation);
    }

    // A fixed number of shards bounds disk usage. A collision conservatively
    // refuses a concurrent registration; it cannot grant duplicate authority.
    let digest = Sha256::digest(format!("{domain}/{label}").as_bytes());
    let key = format!("shard-{:02x}", digest[0]);
    let (file, info) = root
        .open_lock_file(&key, 0o600)
        .map_err(|_| AppleSubprocessError::Operation)?;
    check_owner_policy(
        &info,
        &OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
        current_euid(),
    )
    .map_err(|_| AppleSubprocessError::Operation)?;
    if noko_fsafe::has_extended_acl(&file).map_err(|_| AppleSubprocessError::Operation)? {
        return Err(AppleSubprocessError::Operation);
    }
    let lock = LockFile::from_file(file);
    if !lock
        .try_lock(LockMode::Exclusive)
        .map_err(|_| AppleSubprocessError::Operation)?
    {
        return Err(AppleSubprocessError::Operation);
    }
    Ok(lock)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn shards_are_reused_and_exclusive() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("authority");
        let lock = acquire(&dir, "gui/1", "same").unwrap();
        assert!(acquire(&dir, "gui/1", "same").is_err());
        drop(lock);
        for i in 0..1000 {
            drop(acquire(&dir, "gui/1", &format!("label-{i}")).unwrap());
        }
        assert!(fs::read_dir(&dir).unwrap().count() <= 256);
        assert!(acquire(&dir, "gui/1", "same").is_ok());
    }

    #[test]
    fn refuses_unsafe_directory_and_lock_files() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("authority");
        drop(acquire(&dir, "gui/1", "same").unwrap());
        let lock_path = fs::read_dir(&dir).unwrap().next().unwrap().unwrap().path();
        fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(acquire(&dir, "gui/1", "same").is_err());
        fs::remove_file(&lock_path).unwrap();
        symlink("/dev/null", &lock_path).unwrap();
        assert!(acquire(&dir, "gui/1", "same").is_err());
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(acquire(&dir, "gui/1", "other").is_err());
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn refuses_extended_acls_on_directory_and_opened_lock() {
        use std::process::Command;
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("authority");
        drop(acquire(&dir, "gui/1", "same").unwrap());
        let lock_path = fs::read_dir(&dir).unwrap().next().unwrap().unwrap().path();
        assert!(
            Command::new("/bin/chmod")
                .args(["+a", "everyone allow read"])
                .arg(&lock_path)
                .status()
                .unwrap()
                .success()
        );
        assert!(acquire(&dir, "gui/1", "same").is_err());
        assert!(
            Command::new("/bin/chmod")
                .arg("-N")
                .arg(&lock_path)
                .status()
                .unwrap()
                .success()
        );
        assert!(
            Command::new("/bin/chmod")
                .args(["+a", "everyone allow list"])
                .arg(&dir)
                .status()
                .unwrap()
                .success()
        );
        assert!(acquire(&dir, "gui/1", "same").is_err());
    }
}
