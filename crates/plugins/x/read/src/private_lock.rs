use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, OwnerCheck, Root, StatInfo, check_owner_policy, current_euid};
use std::{
    io, thread,
    time::{Duration, Instant},
};

const PRIVATE_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

pub(crate) enum LockError<E> {
    Path,
    Contended,
    Checkpoint(E),
}

pub(crate) fn acquire<E>(
    root: &Root,
    name: &str,
    mode: LockMode,
    mut checkpoint: impl FnMut() -> Result<(), E>,
) -> Result<(LockFile, StatInfo), LockError<E>> {
    let started = Instant::now();
    let (file, info) = loop {
        checkpoint().map_err(LockError::Checkpoint)?;
        match root.open_lock_file(name, 0o600) {
            Ok(opened) => break opened,
            Err(FsafeError::Io { source, .. })
                if source.kind() == io::ErrorKind::NotFound
                    && started.elapsed() < Duration::from_secs(2) =>
            {
                thread::sleep(Duration::from_millis(5))
            }
            Err(_) => return Err(LockError::Path),
        }
    };
    check_owner_policy(&info, &PRIVATE_FILE, current_euid()).map_err(|_| LockError::Path)?;
    let lock = LockFile::from_file(file);
    loop {
        checkpoint().map_err(LockError::Checkpoint)?;
        if lock.try_lock(mode).map_err(|_| LockError::Contended)? {
            break;
        }
        if started.elapsed() >= Duration::from_secs(2) {
            return Err(LockError::Contended);
        }
        thread::sleep(Duration::from_millis(5));
    }
    let stat = root.stat_at(name).map_err(|_| LockError::Path)?;
    check_owner_policy(&stat.info, &PRIVATE_FILE, current_euid()).map_err(|_| LockError::Path)?;
    if stat.info.identity != info.identity {
        return Err(LockError::Path);
    }
    Ok((lock, stat))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn acquisition_checks_policy_checkpoint_and_identity() {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(dir.path(), true, None).unwrap();
        assert!(matches!(
            acquire(&root, "state.lock", LockMode::Exclusive, || Err::<(), _>(
                "stopped"
            )),
            Err(LockError::Checkpoint("stopped"))
        ));
        let (lock, stat) = acquire(
            &root,
            "state.lock",
            LockMode::Exclusive,
            || Ok::<(), ()>(()),
        )
        .ok()
        .unwrap();
        assert_eq!(
            stat.info.identity,
            root.stat_at("state.lock").unwrap().info.identity
        );
        drop(lock);
        std::fs::set_permissions(
            dir.path().join("state.lock"),
            std::fs::Permissions::from_mode(0o644),
        )
        .unwrap();
        assert!(matches!(
            acquire(
                &root,
                "state.lock",
                LockMode::Exclusive,
                || Ok::<(), ()>(())
            ),
            Err(LockError::Path)
        ));
    }
}
