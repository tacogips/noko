//! Publish a durable identity-only cache before admitting its final name.
use super::super::CacheError;
use super::super::bound_vfs::Reservation;
#[cfg(test)]
use rustix::fs::{self, Mode, OFlags};
use std::{os::fd::OwnedFd, path::Path};

#[cfg(test)]
thread_local! {
    static CRASH_POINT: std::cell::Cell<u8> = const { std::cell::Cell::new(0) };
}
#[cfg(all(test, target_os = "macos"))]
thread_local! {
    static AFTER_SYNC: std::cell::RefCell<Option<Box<dyn FnOnce()>>> = std::cell::RefCell::new(None);
    static BEFORE_HANDOFF: std::cell::RefCell<Option<Box<dyn FnOnce()>>> = std::cell::RefCell::new(None);
}
fn crash_point(point: u8) {
    #[cfg(test)]
    CRASH_POINT.with(|selected| {
        if selected.get() == point {
            std::process::exit(86);
        }
    });
    #[cfg(not(test))]
    let _ = point;
}

pub(super) struct SeedGuard {
    // Close the descriptor before releasing the process-wide reservation.
    pub(super) file: std::fs::File,
    pub(super) reservation: Reservation,
}

pub(super) fn publish(
    root: &Path,
    pinned: &noko_fsafe::Root,
    dir: &OwnedFd,
    leaf: &str,
) -> Result<Option<SeedGuard>, CacheError> {
    let mut db = rusqlite::Connection::open_in_memory()?;
    db.execute_batch("PRAGMA application_id=1380533064; PRAGMA user_version=2;")?;
    crash_point(1);
    let data = db.serialize(rusqlite::MAIN_DB)?;
    crash_point(2);
    match pinned.publish_seed(leaf, &data) {
        Ok(()) => {
            #[cfg(target_os = "macos")]
            let guard = Some(sync_clone(root, dir, leaf, &data)?);
            #[cfg(all(test, target_os = "macos"))]
            BEFORE_HANDOFF.with(|hook| {
                if let Some(callback) = hook.borrow_mut().take() {
                    callback();
                }
            });
            #[cfg(not(target_os = "macos"))]
            let guard = {
                let _ = (root, dir);
                None
            };
            crash_point(3);
            Ok(guard)
        }
        Err(noko_fsafe::FsafeError::AlreadyExists) => Ok(None),
        Err(noko_fsafe::FsafeError::Unsupported) => Err(CacheError::Io(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "cache seed publication unsupported on this filesystem",
        ))),
        Err(noko_fsafe::FsafeError::Io { source, .. }) => Err(CacheError::Io(source)),
        Err(_) => Err(CacheError::ForeignDatabase),
    }
}

#[cfg(target_os = "macos")]
fn sync_clone(
    root: &Path,
    dir: &OwnedFd,
    leaf: &str,
    data: &[u8],
) -> Result<SeedGuard, CacheError> {
    use super::super::bound_vfs::checked_open;
    use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
    use std::os::unix::fs::FileExt;

    let reservation = Reservation::acquire(dir, leaf)?;
    let fd = checked_open(
        dir,
        leaf,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
        Some(reservation.identity()),
    )?;
    let file = std::fs::File::from(fd);
    let verify = || -> Result<(), CacheError> {
        let held_root = fs::fstat(dir).map_err(|e| CacheError::Io(e.into()))?;
        let named_root = fs::statat(fs::CWD, root, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|e| CacheError::Io(e.into()))?;
        if FileType::from_raw_mode(named_root.st_mode) != FileType::Directory
            || (held_root.st_dev, held_root.st_ino) != (named_root.st_dev, named_root.st_ino)
            || named_root.st_uid != rustix::process::geteuid().as_raw()
            || named_root.st_mode & 0o7777 != 0o700
        {
            return Err(CacheError::ForeignDatabase);
        }
        let stat = fs::fstat(&file).map_err(|e| CacheError::Io(e.into()))?;
        let named = fs::statat(dir, leaf, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|e| CacheError::Io(e.into()))?;
        if (stat.st_dev as u64, stat.st_ino as u64) != reservation.identity()
            || (stat.st_dev, stat.st_ino) != (named.st_dev, named.st_ino)
            || FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || FileType::from_raw_mode(named.st_mode) != FileType::RegularFile
            || stat.st_uid != rustix::process::geteuid().as_raw()
            || stat.st_mode & 0o7777 != 0o600
            || stat.st_nlink != 1
            || stat.st_size < 0
            || stat.st_size as usize != data.len()
            || named.st_uid != stat.st_uid
            || named.st_mode != stat.st_mode
            || named.st_nlink != stat.st_nlink
            || named.st_size != stat.st_size
        {
            return Err(CacheError::ForeignDatabase);
        }
        let mut actual = vec![0; data.len()];
        file.read_exact_at(&mut actual, 0)?;
        if actual != data {
            return Err(CacheError::ForeignDatabase);
        }
        let after = fs::fstat(&file).map_err(|e| CacheError::Io(e.into()))?;
        let after_name = fs::statat(dir, leaf, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|e| CacheError::Io(e.into()))?;
        if (
            after.st_dev,
            after.st_ino,
            after.st_size,
            after.st_mode,
            after.st_uid,
            after.st_nlink,
        ) != (
            stat.st_dev,
            stat.st_ino,
            stat.st_size,
            stat.st_mode,
            stat.st_uid,
            stat.st_nlink,
        ) || (
            after_name.st_dev,
            after_name.st_ino,
            after_name.st_size,
            after_name.st_mode,
            after_name.st_uid,
            after_name.st_nlink,
        ) != (
            stat.st_dev,
            stat.st_ino,
            stat.st_size,
            stat.st_mode,
            stat.st_uid,
            stat.st_nlink,
        ) {
            return Err(CacheError::ForeignDatabase);
        }
        Ok(())
    };
    verify()?;
    fs::fsync(&file).map_err(|e| CacheError::Io(e.into()))?;
    fs::fcntl_fullfsync(&file).map_err(|e| CacheError::Io(e.into()))?;
    fs::fsync(dir).map_err(|e| CacheError::Io(e.into()))?;
    #[cfg(test)]
    AFTER_SYNC.with(|hook| {
        if let Some(callback) = hook.borrow_mut().take() {
            callback();
        }
    });
    verify()?;
    Ok(SeedGuard { file, reservation })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[cfg(target_os = "macos")]
    #[test]
    fn post_sync_same_inode_byte_drift_is_rejected() {
        use std::os::unix::fs::MetadataExt;
        use std::rc::Rc;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.join("seed");
        std::fs::write(&path, b"seed bytes").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let inode = std::fs::metadata(&path).unwrap().ino();
        let dir = fs::open(
            &root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        let ran = Rc::new(std::cell::Cell::new(false));
        let callback_ran = Rc::clone(&ran);
        let changed_path = path.clone();
        AFTER_SYNC.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || {
                std::fs::write(&changed_path, b"evil bytes").unwrap();
                callback_ran.set(true);
            }))
        });
        assert!(matches!(
            sync_clone(&root, &dir, "seed", b"seed bytes"),
            Err(CacheError::ForeignDatabase)
        ));
        assert!(ran.get());
        assert_eq!(std::fs::metadata(&path).unwrap().ino(), inode);
        assert_eq!(std::fs::read(&path).unwrap(), b"evil bytes");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn fresh_admission_rejects_identical_replacement_after_sync() {
        use std::os::unix::fs::MetadataExt;
        use std::rc::Rc;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.join("fresh.cache.sqlite");
        let seen = Rc::new(std::cell::RefCell::new(None));
        let callback_seen = Rc::clone(&seen);
        let callback_path = path.clone();
        let old_path = root.join("old-seed");
        BEFORE_HANDOFF.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || {
                let bytes = std::fs::read(&callback_path).unwrap();
                let old_inode = std::fs::metadata(&callback_path).unwrap().ino();
                std::fs::rename(&callback_path, old_path).unwrap();
                std::fs::write(&callback_path, &bytes).unwrap();
                std::fs::set_permissions(&callback_path, std::fs::Permissions::from_mode(0o600))
                    .unwrap();
                let metadata = std::fs::metadata(&callback_path).unwrap();
                assert_ne!(metadata.ino(), old_inode);
                *callback_seen.borrow_mut() = Some((metadata.ino(), metadata.mode(), bytes));
            }))
        });
        let result = super::super::execute(&root, &path, None, false, None, |_| Ok(()));
        assert!(matches!(result, Err(CacheError::ForeignDatabase)));
        let (inode, mode, bytes) = seen.borrow_mut().take().expect("handoff callback ran");
        let metadata = std::fs::metadata(&path).unwrap();
        assert_eq!((metadata.ino(), metadata.mode()), (inode, mode));
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn synced_seed_pins_verified_bytes_and_rejects_replacements() {
        use super::super::super::bound_vfs::checked_open;
        use rustix::fs::FileType;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let dir = fs::open(
            &root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        let path = root.join("seed");
        std::fs::write(&path, b"seed bytes").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert!(sync_clone(&root, &dir, "seed", b"other data").is_err());
        assert_eq!(std::fs::read(&path).unwrap(), b"seed bytes");
        let guard = sync_clone(&root, &dir, "seed", b"seed bytes").unwrap();
        assert!(Reservation::acquire(&dir, "seed").is_err());
        std::fs::rename(&path, root.join("old")).unwrap();
        std::fs::write(&path, b"seed bytes").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let replacement = checked_open(
            &dir,
            "seed",
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
            Some(guard.reservation.identity()),
        )
        .unwrap();
        let stat = fs::fstat(&replacement).unwrap();
        assert_eq!(FileType::from_raw_mode(stat.st_mode), FileType::RegularFile);
        assert_ne!(
            (stat.st_dev as u64, stat.st_ino as u64),
            guard.reservation.identity()
        );
        assert_eq!(std::fs::read(&path).unwrap(), b"seed bytes");
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn synced_seed_rejects_replaced_root() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("root");
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(root.join("seed"), b"seed bytes").unwrap();
        std::fs::set_permissions(root.join("seed"), std::fs::Permissions::from_mode(0o600))
            .unwrap();
        let dir = fs::open(
            &root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        std::fs::rename(&root, base.join("old")).unwrap();
        std::fs::create_dir(&root).unwrap();
        assert!(sync_clone(&root, &dir, "seed", b"seed bytes").is_err());
        assert_eq!(std::fs::read(base.join("old/seed")).unwrap(), b"seed bytes");
    }

    #[test]
    fn crash_child() {
        let root = std::env::current_dir().unwrap();
        let Ok(point) = std::fs::read_to_string(root.join("crash-point")) else {
            return;
        };
        CRASH_POINT.with(|value| value.set(point.parse().unwrap()));
        let pinned = noko_fsafe::Root::open(&root, true, None).unwrap();
        let dir = fs::open(
            &root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        publish(&root, &pinned, &dir, "crash.cache.sqlite").unwrap();
        panic!("selected crash point was not reached");
    }

    #[test]
    fn interrupted_first_publication_retries() {
        for point in 1..=3 {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().canonicalize().unwrap();
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
            std::fs::write(root.join("crash-point"), point.to_string()).unwrap();
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "cache::admission::seed::tests::crash_child",
                    "--nocapture",
                ])
                .current_dir(&root)
                .status()
                .unwrap();
            assert_eq!(status.code(), Some(86), "crash point {point}");
            assert_eq!(root.join("crash.cache.sqlite").exists(), point == 3);
            let result = super::super::execute(
                &root,
                &root.join("crash.cache.sqlite"),
                None,
                false,
                None,
                |tx| {
                    let count: i64 =
                        tx.query_row("SELECT count(*) FROM cache_entries", [], |r| r.get(0))?;
                    assert_eq!(count, 0);
                    Ok(())
                },
            );
            assert!(result.is_ok(), "retry at point {point}: {result:?}");
        }
    }
}
