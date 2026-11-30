use super::*;

/// Remove only canonical, private pre-journal package stage containers.
#[cfg(unix)]
pub(super) fn sweep_package_orphans(
    guard: &StoreGuard,
    scope: &noko_fsafe::Root,
    preserve: &str,
) -> Result<(), TransactionError> {
    use noko_fsafe::{FileKind, FsafeError, SyncMode};
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let root = guard.root();
    match root.stat_at(JOURNAL_NAME) {
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
        Ok(_) => return Err(TransactionError::Unsafe),
        Err(error) => return Err(error.into()),
    }
    let mut candidates = Vec::new();
    for name in root.names_at("")? {
        let Some(id) = name.strip_prefix(".noko-pkg-stage-") else {
            continue;
        };
        let Ok(parsed) = uuid::Uuid::parse_str(id) else {
            continue;
        };
        if parsed.to_string() != id || id == preserve {
            continue;
        }
        let info = root.stat_at(&name)?.info;
        if info.kind != FileKind::Directory
            || info.uid != noko_fsafe::current_euid()
            || info.mode & 0o7777 != 0o700
        {
            return Err(TransactionError::Unsafe);
        }
        let stage = root.open_dir(&name)?;
        if stage.identity() != info.identity {
            return Err(TransactionError::Unsafe);
        }
        let entries = stage.names_at("")?;
        for entry in &entries {
            if !noko_fsafe::valid_component(entry.as_bytes())
                || stage.stat_at(entry)?.info.kind != FileKind::Directory
            {
                return Err(TransactionError::Unsafe);
            }
            let tree = stage.open_dir(entry)?;
            crate::integrity::inspect_pinned_package(&tree)
                .map_err(|_| TransactionError::Unsafe)?;
            crate::txn_target_digest::observe_target(&stage, entry)
                .map_err(|_| TransactionError::Unsafe)?;
        }
        candidates.push((name, stage, entries));
    }
    let mut receipt_candidates = Vec::new();
    match root.open_dir(".pkg-admissions") {
        Ok(receipts) => {
            let info = receipts.stat_at("")?.info;
            if info.kind != FileKind::Directory
                || info.uid != noko_fsafe::current_euid()
                || info.mode & 0o7777 != 0o700
            {
                return Err(TransactionError::Unsafe);
            }
            for name in receipts.names_at("")? {
                let Some(id) = name.strip_prefix(".noko-receipt-stage-") else {
                    continue;
                };
                let Ok(parsed) = uuid::Uuid::parse_str(id) else {
                    continue;
                };
                if parsed.to_string() != id || id == preserve {
                    continue;
                }
                let stat = receipts.stat_at(&name)?.info;
                if stat.kind != FileKind::Directory
                    || stat.uid != noko_fsafe::current_euid()
                    || stat.mode & 0o7777 != 0o700
                {
                    return Err(TransactionError::Unsafe);
                }
                let stage = receipts.open_dir(&name)?;
                if stage.identity() != stat.identity {
                    return Err(TransactionError::Unsafe);
                }
                let entries = stage.names_at("")?;
                for entry in &entries {
                    let info = stage.stat_at(entry)?.info;
                    if !noko_fsafe::valid_component(entry.as_bytes())
                        || !entry.ends_with(".json")
                        || entry.starts_with('.')
                        || info.kind != FileKind::Regular
                        || info.uid != noko_fsafe::current_euid()
                        || info.mode & 0o7777 != 0o600
                        || info.nlink != 1
                    {
                        return Err(TransactionError::Unsafe);
                    }
                    let bytes = stage.read_file(entry, 16 * 1024 * 1024)?;
                    serde_json::from_slice::<serde_json::Value>(&bytes)
                        .map_err(|_| TransactionError::Unsafe)?;
                }
                receipt_candidates.push((name, stage, entries));
            }
            for (name, stage, entries) in &receipt_candidates {
                if receipts.open_dir(name)?.identity() != stage.identity()
                    || stage.names_at("")? != *entries
                {
                    return Err(TransactionError::Unsafe);
                }
            }
        }
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
        Err(error) => return Err(error.into()),
    }
    let mut lock_candidates = Vec::new();
    for name in scope.names_at("")? {
        let id = [".noko-lock-stage-", ".noko-lock-backup-"]
            .into_iter()
            .find_map(|prefix| {
                name.strip_prefix(prefix)
                    .and_then(|s| s.strip_suffix(".json"))
            });
        let Some(id) = id else { continue };
        let Ok(parsed) = uuid::Uuid::parse_str(id) else {
            continue;
        };
        if parsed.to_string() != id || id == preserve {
            continue;
        }
        let info = scope.stat_at(&name)?.info;
        if info.kind != FileKind::Regular
            || info.uid != noko_fsafe::current_euid()
            || info.mode & 0o7777 != 0o600
            || info.nlink != 1
        {
            return Err(TransactionError::Unsafe);
        }
        let bytes = scope.read_file_checked(
            &name,
            16 * 1024 * 1024,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )?;
        crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
        lock_candidates.push((name, info.identity));
    }
    for (name, stage, entries) in candidates {
        guard.require_current_lock()?;
        if root.open_dir(&name)?.identity() != stage.identity() || stage.names_at("")? != entries {
            return Err(TransactionError::Unsafe);
        }
        root.remove_sealed_tree(&name)?;
        root.sync_dir(SyncMode::StandardFsync)?;
    }
    if !receipt_candidates.is_empty() {
        let receipts = root.open_dir(".pkg-admissions")?;
        for (name, stage, entries) in receipt_candidates {
            guard.require_current_lock()?;
            if receipts.open_dir(&name)?.identity() != stage.identity()
                || stage.names_at("")? != entries
            {
                return Err(TransactionError::Unsafe);
            }
            receipts.remove_sealed_tree(&name)?;
        }
        receipts.sync_dir(SyncMode::StandardFsync)?;
    }
    for (name, identity) in lock_candidates {
        guard.require_current_lock()?;
        if scope.stat_at(&name)?.info.identity != identity {
            return Err(TransactionError::Unsafe);
        }
        scope.unlink_at(&name)?;
    }
    scope.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
