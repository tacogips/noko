//! Durable package transaction journal operations.
//!
//! The caller retains the same exclusive store guard across transaction operations.
use std::collections::HashSet;
use std::io;

use crate::pkgtxn::{self, JOURNAL_NAME, JournalError, Record};
use crate::store_lock::{StoreGuard, StoreLockError};

#[cfg(unix)]
mod flat;
#[cfg(unix)]
pub(crate) use flat::assembly::open_package_recipe;
#[cfg(unix)]
pub(crate) use flat::early_preparation_input;
#[cfg(unix)]
mod roots;
#[cfg(unix)]
pub(crate) use roots::TransactionRoots;
#[cfg(all(unix, test))]
mod compat;
#[cfg(all(unix, test))]
use compat::*;

#[derive(Debug, thiserror::Error)]
pub(crate) enum TransactionError {
    #[error(transparent)]
    Lock(#[from] StoreLockError),
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Journal(#[from] JournalError),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    JournalIo(#[from] crate::txn_journal_io::JournalIoError),
    #[error(transparent)]
    Layout(#[from] crate::txn_target_layout::TargetLayoutError),
    #[error(transparent)]
    Target(#[from] crate::txn_target_digest::TargetDigestError),
    #[error(transparent)]
    TargetIo(#[from] crate::txn_target_io::TargetIoError),
    #[error(transparent)]
    SkillStage(#[from] crate::txn_skill_stage::SkillStageError),
    #[error("unsafe package transaction entry")]
    Unsafe,
    #[error("package database synchronization failed: {0}")]
    DbSync(String),
}

/// Publish one self-checksummed record with a durable same-directory rename.
#[cfg(unix)]
pub(crate) fn persist_journal(
    guard: &StoreGuard,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    let bytes = pkgtxn::encode(record, authorized)?;
    Ok(crate::txn_journal_io::persist(guard, &bytes)?)
}

/// Sweep only canonical, dedicated journal temporary leaves while locked.
#[cfg(unix)]
pub(crate) fn sweep_journal_temps(guard: &StoreGuard) -> Result<(), TransactionError> {
    Ok(crate::txn_journal_io::sweep(guard)?)
}

/// Inspect the complete transaction before a caller performs recovery mutations.
/// The target observer must hash verified files or trees without following links.
#[cfg(unix)]
pub(crate) fn classify_recovery_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    mut observe_target: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<crate::pkgtxn_recover::Recovery, TransactionError> {
    let scope = roots.scope;
    use crate::pkgtxn_recover::{self, Observation};
    use std::fmt::Write as _;

    guard.require_exclusive()?;
    guard.require_current_lock()?;
    roots.validate(record)?;
    let packages = scope.open_dir("packages")?;
    if packages.identity() != guard.root().identity() {
        return Err(TransactionError::Unsafe);
    }
    pkgtxn::validate(record, authorized)?;
    let lock_digest = match roots.read_selected(record)? {
        Some(bytes) => {
            crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
            let mut digest = String::from("sha256:");
            for byte in ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref() {
                let _ = write!(digest, "{byte:02x}");
            }
            Some(digest)
        }
        None => None,
    };
    let mut observations = Vec::with_capacity(record.targets.len());
    for target in &record.targets {
        observations.push(Observation {
            live: observe_target(scope, &target.live_path)?,
            backup: observe_target(scope, &target.backup_path)?,
        });
    }
    guard.require_current_lock()?;
    Ok(pkgtxn_recover::classify(
        record,
        authorized,
        lock_digest.as_deref(),
        &observations,
    )?)
}

/// Publish pre-staged targets only after validating every input and preimage.
#[cfg(unix)]
pub(crate) fn apply_targets_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    mut observe: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<(), TransactionError> {
    let scope = roots.scope;
    use crate::pkgtxn_recover::{Recovery, RollbackAction};
    use noko_fsafe::{FileKind, FsafeError, SyncMode};
    use std::path::Path;
    if record.phase != pkgtxn::Phase::Preparing {
        return Err(TransactionError::Unsafe);
    }
    let recovery = classify_recovery_with_roots(guard, roots, record, authorized, &mut observe)?;
    let Recovery::RollBack(actions) = recovery else {
        return Err(TransactionError::Unsafe);
    };
    if actions.iter().any(|action| *action != RollbackAction::None) {
        return Err(TransactionError::Unsafe);
    }
    let mut staged = Vec::with_capacity(record.targets.len());
    for target in &record.targets {
        let backup = Path::new(&target.backup_path);
        let backup_dir = backup.parent().ok_or(TransactionError::Unsafe)?;
        let name = backup_dir
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(TransactionError::Unsafe)?;
        let stage_dir = name.replacen("-backup-", "-stage-", 1);
        if stage_dir == name {
            return Err(TransactionError::Unsafe);
        }
        let path = backup_dir
            .parent()
            .ok_or(TransactionError::Unsafe)?
            .join(stage_dir)
            .join(backup.file_name().ok_or(TransactionError::Unsafe)?);
        let path = path.to_str().ok_or(TransactionError::Unsafe)?.to_owned();
        if observe(scope, &path)? != target.after_digest {
            return Err(TransactionError::Unsafe);
        }
        if target.after_digest.is_some() {
            guard.require_current_lock()?;
            scope.sync_tree(&path, SyncMode::StandardFsync)?;
        }
        staged.push(path);
    }
    record.phase = pkgtxn::Phase::ApplyingTrees;
    persist_journal(guard, record, authorized)?;
    for (target, stage) in record.targets.iter().zip(staged) {
        let live_parent = Path::new(&target.live_path)
            .parent()
            .and_then(|p| p.to_str())
            .ok_or(TransactionError::Unsafe)?;
        if target.before_digest.is_some() {
            let backup_parent = Path::new(&target.backup_path)
                .parent()
                .and_then(|p| p.to_str())
                .ok_or(TransactionError::Unsafe)?;
            match scope.stat_at(backup_parent) {
                Ok(stat) if stat.info.kind == FileKind::Directory => (),
                Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
                    scope.mkdir_at(backup_parent, 0o700)?;
                    scope
                        .open_dir(live_parent)?
                        .sync_dir(SyncMode::StandardFsync)?;
                }
                Ok(_) => return Err(TransactionError::Unsafe),
                Err(error) => return Err(error.into()),
            }
            guard.require_current_lock()?;
            scope.rename_exclusive(&target.live_path, &target.backup_path)?;
            scope
                .open_dir(live_parent)?
                .sync_dir(SyncMode::StandardFsync)?;
            scope
                .open_dir(backup_parent)?
                .sync_dir(SyncMode::StandardFsync)?;
        }
        if target.after_digest.is_some() {
            guard.require_current_lock()?;
            scope.rename_exclusive(&stage, &target.live_path)?;
            scope
                .open_dir(live_parent)?
                .sync_dir(SyncMode::StandardFsync)?;
            let stage_parent = Path::new(&stage)
                .parent()
                .and_then(|p| p.to_str())
                .ok_or(TransactionError::Unsafe)?;
            scope
                .open_dir(stage_parent)?
                .sync_dir(SyncMode::StandardFsync)?;
        }
    }
    Ok(())
}

/// Commit applied targets at the lock rename or committed journal rename.
#[cfg(unix)]
pub(crate) fn commit_targets_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    mut observe: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<(), TransactionError> {
    let scope = roots.scope;
    use crate::pkgtxn_recover::Recovery;
    use noko_fsafe::SyncMode;
    use std::fmt::Write as _;
    if record.phase != pkgtxn::Phase::ApplyingTrees {
        return Err(TransactionError::Unsafe);
    }
    if !matches!(
        classify_recovery_with_roots(guard, roots, record, authorized, &mut observe)?,
        Recovery::RollBack(_)
    ) {
        return Err(TransactionError::Unsafe);
    }
    for target in &record.targets {
        if observe(scope, &target.live_path)? != target.after_digest {
            return Err(TransactionError::Unsafe);
        }
    }
    if record.lock_changed {
        let stage = format!(".noko-lock-stage-{}.json", record.transaction_id);
        let bytes = roots.read_leaf(&stage)?.ok_or(TransactionError::Unsafe)?;
        crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
        let mut digest = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref() {
            let _ = write!(digest, "{byte:02x}");
        }
        if digest != record.after_lock_digest {
            return Err(TransactionError::Unsafe);
        }
        guard.require_current_lock()?;
        roots.lock.sync_tree(&stage, SyncMode::StandardFsync)?;
        record.phase = pkgtxn::Phase::CommittingLock;
        persist_journal(guard, record, authorized)?;
        guard.require_current_lock()?;
        roots.lock.rename_at(&stage, "noko-lock.json")?;
        roots.lock.sync_dir(SyncMode::StandardFsync)?;
    }
    record.phase = pkgtxn::Phase::Committed;
    persist_journal(guard, record, authorized)?;
    Ok(())
}

/// Restore pre-operation targets after classifying all live and backup states.
/// The observer must reject unsafe entries and hash files and trees according to
/// their projection type. Journal retirement is a separate step.
#[cfg(unix)]
pub(crate) fn rollback_targets_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    mut observe: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<(), TransactionError> {
    let scope = roots.scope;
    use crate::pkgtxn_recover::{Recovery, RollbackAction};
    use noko_fsafe::{FileKind, FsafeError, SyncMode};
    use std::path::Path;

    let recovery = classify_recovery_with_roots(guard, roots, record, authorized, &mut observe)?;
    let Recovery::RollBack(actions) = recovery else {
        return Err(TransactionError::Unsafe);
    };
    let mut discards = Vec::with_capacity(record.targets.len());
    for target in &record.targets {
        let backup = Path::new(&target.backup_path);
        let dir = backup.parent().ok_or(TransactionError::Unsafe)?;
        let container = dir
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or(TransactionError::Unsafe)?;
        let discard_dir = container.replacen("-backup-", "-discard-", 1);
        if discard_dir == container {
            return Err(TransactionError::Unsafe);
        }
        let parent = dir.parent().ok_or(TransactionError::Unsafe)?;
        let path = parent
            .join(&discard_dir)
            .join(backup.file_name().ok_or(TransactionError::Unsafe)?);
        let path = path.to_str().ok_or(TransactionError::Unsafe)?.to_owned();
        let observed = observe(scope, &path)?;
        if observed.is_some() && observed != target.after_digest {
            return Err(TransactionError::Unsafe);
        }
        discards.push((
            parent.to_str().ok_or(TransactionError::Unsafe)?.to_owned(),
            discard_dir,
            path,
            observed.is_some(),
        ));
    }
    for ((target, action), (parent, discard_dir, discard, exists)) in
        record.targets.iter().zip(actions).zip(discards)
    {
        guard.require_current_lock()?;
        if exists {
            match scope.stat_at(&discard)?.info.kind {
                FileKind::Regular => scope.unlink_at(&discard)?,
                FileKind::Directory => scope.remove_sealed_tree(&discard)?,
                _ => return Err(TransactionError::Unsafe),
            }
            scope
                .open_dir(
                    Path::new(&discard)
                        .parent()
                        .and_then(|p| p.to_str())
                        .ok_or(TransactionError::Unsafe)?,
                )?
                .sync_dir(SyncMode::StandardFsync)?;
        }
        if matches!(
            action,
            RollbackAction::Vacate | RollbackAction::VacateThenRestore
        ) {
            let container = Path::new(&parent).join(discard_dir);
            let container = container.to_str().ok_or(TransactionError::Unsafe)?;
            match scope.stat_at(container) {
                Ok(stat) if stat.info.kind == FileKind::Directory => (),
                Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
                    scope.mkdir_at(container, 0o700)?;
                    scope.open_dir(&parent)?.sync_dir(SyncMode::StandardFsync)?;
                }
                Ok(_) => return Err(TransactionError::Unsafe),
                Err(error) => return Err(error.into()),
            }
            guard.require_current_lock()?;
            scope.rename_exclusive(&target.live_path, &discard)?;
            scope.open_dir(&parent)?.sync_dir(SyncMode::StandardFsync)?;
            scope
                .open_dir(container)?
                .sync_dir(SyncMode::StandardFsync)?;
        }
        if matches!(
            action,
            RollbackAction::Restore | RollbackAction::VacateThenRestore
        ) {
            guard.require_current_lock()?;
            scope.rename_exclusive(&target.backup_path, &target.live_path)?;
            scope.open_dir(&parent)?.sync_dir(SyncMode::StandardFsync)?;
            let backup_parent = Path::new(&target.backup_path)
                .parent()
                .and_then(|p| p.to_str())
                .ok_or(TransactionError::Unsafe)?;
            scope
                .open_dir(backup_parent)?
                .sync_dir(SyncMode::StandardFsync)?;
        }
    }
    Ok(())
}

type OwnedArtifacts = (
    Vec<String>,
    Vec<String>,
    std::collections::BTreeMap<String, HashSet<String>>,
);

#[cfg(unix)]
fn preflight_artifacts_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    mut observe: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<OwnedArtifacts, TransactionError> {
    let scope = roots.scope;
    use noko_fsafe::{FileKind, FsafeError};
    use std::fmt::Write as _;
    use std::path::Path;
    let journal = guard.root().read_file(JOURNAL_NAME, 16 * 1024 * 1024)?;
    if pkgtxn::decode(&journal, authorized)? != *record {
        return Err(TransactionError::Unsafe);
    }
    let mut artifacts = Vec::new();
    let mut lock_artifacts = Vec::new();
    let mut containers: std::collections::BTreeMap<String, HashSet<String>> =
        std::collections::BTreeMap::new();
    for target in &record.targets {
        let backup = Path::new(&target.backup_path);
        let dir = backup.parent().ok_or(TransactionError::Unsafe)?;
        let base = dir
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or(TransactionError::Unsafe)?;
        let parent = dir.parent().ok_or(TransactionError::Unsafe)?;
        let leaf = backup.file_name().ok_or(TransactionError::Unsafe)?;
        for (kind, expected) in [
            ("backup", &target.before_digest),
            ("stage", &target.after_digest),
            ("discard", &target.after_digest),
        ] {
            let name = base.replacen("-backup-", &format!("-{kind}-"), 1);
            let container = parent.join(name);
            let container_string = container
                .to_str()
                .ok_or(TransactionError::Unsafe)?
                .to_owned();
            let leaf_string = leaf.to_str().ok_or(TransactionError::Unsafe)?.to_owned();
            containers
                .entry(container_string)
                .or_default()
                .insert(leaf_string);
            let path = container
                .join(leaf)
                .to_str()
                .ok_or(TransactionError::Unsafe)?
                .to_owned();
            let observed = observe(scope, &path)?;
            if observed.is_some() && observed != *expected {
                return Err(TransactionError::Unsafe);
            }
            if observed.is_some() {
                artifacts.push(path);
            }
        }
    }
    for (container, allowed) in &containers {
        match scope.names_at(container) {
            Ok(names) if names.iter().all(|name| allowed.contains(name)) => {
                let stat = scope.stat_at(container)?;
                if stat.info.kind != FileKind::Directory
                    || stat.info.uid != noko_fsafe::current_euid()
                    || stat.info.mode & 0o7777 != 0o700
                    || scope.open_dir(container)?.identity() != stat.info.identity
                {
                    return Err(TransactionError::Unsafe);
                }
            }
            Ok(_) => return Err(TransactionError::Unsafe),
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error.into()),
        }
    }
    for (kind, expected) in [
        ("backup", record.before_lock_digest.as_ref()),
        ("stage", Some(&record.after_lock_digest)),
    ] {
        let path = format!(".noko-lock-{kind}-{}.json", record.transaction_id);
        match roots.lock.stat_at(&path) {
            Ok(stat) if stat.info.kind == FileKind::Regular && stat.info.nlink == 1 => {
                let bytes = roots.read_leaf(&path)?.ok_or(TransactionError::Unsafe)?;
                crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
                let mut digest = String::from("sha256:");
                for byte in ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref() {
                    let _ = write!(digest, "{byte:02x}");
                }
                if Some(&digest) != expected {
                    return Err(TransactionError::Unsafe);
                }
                lock_artifacts.push(path);
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
            Ok(_) => return Err(TransactionError::Unsafe),
            Err(error) => return Err(error.into()),
        }
    }
    Ok((artifacts, lock_artifacts, containers))
}

/// Retire a classified transaction only after all owned artifacts are verified.
#[cfg(unix)]
pub(crate) fn retire_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    mut observe: impl FnMut(&noko_fsafe::Root, &str) -> Result<Option<String>, TransactionError>,
) -> Result<(), TransactionError> {
    let scope = roots.scope;
    use crate::pkgtxn_recover::{Recovery, RollbackAction};
    use noko_fsafe::{FileKind, FsafeError, SyncMode};
    use std::path::Path;
    let recovery = classify_recovery_with_roots(guard, roots, record, authorized, &mut observe)?;
    if let Recovery::RollBack(actions) = recovery
        && actions.iter().any(|a| *a != RollbackAction::None)
    {
        return Err(TransactionError::Unsafe);
    }
    let (artifacts, lock_artifacts, containers) =
        preflight_artifacts_with_roots(guard, roots, record, authorized, &mut observe)?;
    for path in artifacts {
        guard.require_current_lock()?;
        match scope.stat_at(&path)?.info.kind {
            FileKind::Regular => scope.unlink_at(&path)?,
            FileKind::Directory => scope.remove_sealed_tree(&path)?,
            _ => return Err(TransactionError::Unsafe),
        }
        let parent = Path::new(&path)
            .parent()
            .and_then(|p| p.to_str())
            .ok_or(TransactionError::Unsafe)?;
        scope.open_dir(parent)?.sync_dir(SyncMode::StandardFsync)?;
    }
    for path in lock_artifacts {
        guard.require_current_lock()?;
        roots.lock.unlink_at(&path)?;
    }
    roots.lock.sync_dir(SyncMode::StandardFsync)?;
    for container in containers.keys() {
        let path = Path::new(container);
        let parent_path = path
            .parent()
            .and_then(|p| p.to_str())
            .ok_or(TransactionError::Unsafe)?;
        let parent = scope.open_dir(parent_path)?;
        guard.require_current_lock()?;
        match scope.stat_at(container) {
            Ok(stat) => {
                if stat.info.kind != FileKind::Directory
                    || stat.info.uid != noko_fsafe::current_euid()
                    || stat.info.mode & 0o7777 != 0o700
                {
                    return Err(TransactionError::Unsafe);
                }
                let pinned = scope.open_dir(container)?;
                if pinned.identity() != stat.info.identity || !pinned.names_at("")?.is_empty() {
                    return Err(TransactionError::Unsafe);
                }
                parent.require_identity()?;
                if scope.open_dir(container)?.identity() != pinned.identity() {
                    return Err(TransactionError::Unsafe);
                }
                scope.remove_sealed_tree(container)?;
                parent.sync_dir(SyncMode::StandardFsync)?;
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error.into()),
        }
    }
    sweep_journal_temps(guard)?;
    guard.require_current_lock()?;
    guard.root().unlink_at(JOURNAL_NAME)?;
    guard.root().sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}

#[cfg(unix)]
pub(crate) fn recover_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        flat::recover_with_hook(guard, roots, authorized, hook)
    } else if hook.is_none() {
        recover_with_roots(guard, roots, authorized)
    } else {
        Err(TransactionError::Unsafe)
    }
}

#[cfg(unix)]
pub(crate) fn execute_removal_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    removed_package: &str,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        let hint = flat::PrepareHint {
            operation: crate::DbSyncOperation::Remove,
            staged_packages: Vec::new(),
            removed_packages: vec![removed_package.to_owned()],
        };
        flat::execute_with_hook_and_hint(
            guard,
            roots,
            record,
            authorized,
            new_lock,
            None,
            hook,
            Some(&hint),
        )
    } else if hook.is_none() {
        execute_with_roots(guard, roots, record, authorized, new_lock)
    } else {
        Err(TransactionError::Unsafe)
    }
}

#[cfg(unix)]
pub(crate) fn execute_batch_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    batch: &crate::package_store::StagedBatch,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    operation: crate::DbSyncOperation,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        flat::publish_batch_with_hook(guard, roots, batch, authorized, new_lock, operation, hook)
    } else if hook.is_none() {
        execute_batch_with_roots(guard, roots, batch, authorized, new_lock)
    } else {
        Err(TransactionError::Unsafe)
    }
}

/// Resolve a pending journal under the same exclusive persistent guard.
/// Authorization must come from independently captured package and skill paths.
#[cfg(unix)]
pub(crate) fn recover_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        return flat::recover(guard, roots, authorized);
    }
    let scope = roots.scope;
    use crate::pkgtxn_recover::Recovery;
    use noko_fsafe::{FileKind, FsafeError};
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    roots.require_selected()?;
    if scope.open_dir("packages")?.identity() != guard.root().identity() {
        return Err(TransactionError::Unsafe);
    }
    let bytes = match guard.root().stat_at(JOURNAL_NAME) {
        Ok(stat) if stat.info.kind == FileKind::Regular && stat.info.nlink == 1 => {
            guard.root().read_file(JOURNAL_NAME, 16 * 1024 * 1024)?
        }
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
            return sweep_journal_temps(guard);
        }
        Ok(_) => return Err(TransactionError::Unsafe),
        Err(error) => return Err(error.into()),
    };
    let record = pkgtxn::decode(&bytes, authorized)?;
    let observe = |root: &noko_fsafe::Root, path: &str| {
        crate::txn_target_digest::observe_target(root, path).map_err(|_| TransactionError::Unsafe)
    };
    let recovery = classify_recovery_with_roots(guard, roots, &record, authorized, observe)?;
    preflight_artifacts_with_roots(guard, roots, &record, authorized, observe)?;
    if matches!(recovery, Recovery::RollForward) {
        roots.lock.sync_dir(noko_fsafe::SyncMode::StandardFsync)?;
    }
    if let Recovery::RollBack(actions) = &recovery {
        if actions
            .iter()
            .any(|action| *action != crate::pkgtxn_recover::RollbackAction::None)
            && record.before_lock_digest.is_some()
        {
            let path = format!(".noko-lock-backup-{}.json", record.transaction_id);
            let stat = roots.lock.stat_at(&path)?;
            if stat.info.kind != FileKind::Regular || stat.info.nlink != 1 {
                return Err(TransactionError::Unsafe);
            }
        }
        rollback_targets_with_roots(guard, roots, &record, authorized, observe)?;
    }
    retire_with_roots(guard, roots, &record, authorized, observe)
}

#[cfg(unix)]
mod orphans;

/// Execute a transaction whose targets were independently admitted and staged.
/// Callers must construct the record and authorized paths from trusted inputs,
/// and verify package admission digests before entering this function.
#[cfg(unix)]
pub(crate) fn execute_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        return flat::execute(guard, roots, record, authorized, new_lock, None);
    }
    let scope = roots.scope;
    use noko_fsafe::{FsafeError, SyncMode};
    use std::fmt::Write as _;
    use std::path::Path;
    if record.lock_authority.is_none() {
        return Err(TransactionError::Unsafe);
    }
    pkgtxn::validate(record, authorized)?;
    roots.validate(record)?;
    // Recovery requires independently captured authority and must already have
    // completed before the caller constructs this operation's target set.
    match guard.root().stat_at(JOURNAL_NAME) {
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
        Ok(_) => return Err(TransactionError::Unsafe),
        Err(error) => return Err(error.into()),
    }
    if record.phase != pkgtxn::Phase::Preparing {
        return Err(TransactionError::Unsafe);
    }
    pkgtxn::validate(record, authorized)?;
    crate::lockfile::LockFile::decode(new_lock).map_err(|_| TransactionError::Unsafe)?;
    let hash = |bytes: &[u8]| {
        let mut digest = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            let _ = write!(digest, "{byte:02x}");
        }
        digest
    };
    if hash(new_lock) != record.after_lock_digest {
        return Err(TransactionError::Unsafe);
    }
    let before = match roots.read_selected(record) {
        Ok(Some(bytes)) => {
            crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
            Some(bytes)
        }
        Ok(None) => None,
        Err(error) => return Err(error),
    };
    if before.as_deref().map(hash) != record.before_lock_digest {
        return Err(TransactionError::Unsafe);
    }
    let observe = |root: &noko_fsafe::Root, path: &str| {
        crate::txn_target_digest::observe_target(root, path).map_err(|_| TransactionError::Unsafe)
    };
    for target in &record.targets {
        if observe(scope, &target.live_path)? != target.before_digest
            || observe(scope, &target.backup_path)?.is_some()
        {
            return Err(TransactionError::Unsafe);
        }
        let backup = Path::new(&target.backup_path);
        let dir = backup.parent().ok_or(TransactionError::Unsafe)?;
        let name = dir
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(TransactionError::Unsafe)?;
        let stage_name = name.replacen("-backup-", "-stage-", 1);
        if stage_name == name {
            return Err(TransactionError::Unsafe);
        }
        let stage = dir
            .parent()
            .ok_or(TransactionError::Unsafe)?
            .join(stage_name)
            .join(backup.file_name().ok_or(TransactionError::Unsafe)?);
        let stage = stage.to_str().ok_or(TransactionError::Unsafe)?;
        if observe(scope, stage)? != target.after_digest {
            return Err(TransactionError::Unsafe);
        }
        if target.after_digest.is_some() {
            scope.sync_tree(stage, SyncMode::StandardFsync)?;
        }
    }
    let backup = format!(".noko-lock-backup-{}.json", record.transaction_id);
    let stage = format!(".noko-lock-stage-{}.json", record.transaction_id);
    for path in [&backup, &stage] {
        match roots.lock.stat_at(path) {
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => (),
            Ok(_) => return Err(TransactionError::Unsafe),
            Err(error) => return Err(error.into()),
        }
    }
    orphans::sweep_package_orphans(guard, roots.lock, &record.transaction_id)?;
    guard.require_current_lock()?;
    if let Some(bytes) = before {
        roots.lock.write_atomic(&backup, &bytes, 0o600)?;
    }
    roots.lock.write_atomic(&stage, new_lock, 0o600)?;
    roots.lock.sync_dir(SyncMode::StandardFsync)?;
    persist_journal(guard, record, authorized)?;
    apply_targets_with_roots(guard, roots, record, authorized, observe)?;
    commit_targets_with_roots(guard, roots, record, authorized, observe)?;
    retire_with_roots(guard, roots, record, authorized, observe)
}

/// Publish a previously admitted same-scope batch, including detached receipts.
/// Skill destinations require a separately pinned trusted-root mapping.
#[cfg(unix)]
pub(crate) fn execute_batch_with_roots(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    batch: &crate::package_store::StagedBatch,
    recovery_authorized: &HashSet<String>,
    new_lock: &[u8],
) -> Result<(), TransactionError> {
    if roots.skill_scope.is_some() {
        return flat::publish_batch(guard, roots, batch, recovery_authorized, new_lock);
    }
    let scope = roots.scope;
    use noko_fsafe::{FileKind, FsafeError, SyncMode};
    use std::fmt::Write as _;
    roots.require_selected()?;
    recover_with_roots(guard, roots, recovery_authorized)?;
    if !batch.skills.is_empty() || batch.packages.is_empty() {
        return Err(TransactionError::Unsafe);
    }
    let lock = crate::lockfile::LockFile::decode(new_lock).map_err(|_| TransactionError::Unsafe)?;
    let id = batch.transaction_id.to_string();
    let mut allowed = HashSet::new();
    let mut captured = Vec::new();
    for package in &batch.packages {
        let key = crate::index::package_filesystem_key(&package.name);
        if package.live_path != key || package.stage_path != format!(".noko-pkg-stage-{id}/{key}") {
            return Err(TransactionError::Unsafe);
        }
        let stage = guard.root().open_dir(&package.stage_path)?;
        let inspected = crate::integrity::inspect_pinned_package(&stage)
            .map_err(|_| TransactionError::Unsafe)?;
        let entry = lock
            .packages
            .get(&package.name)
            .ok_or(TransactionError::Unsafe)?;
        if inspected.digest()
            != entry
                .trusted_digest()
                .map_err(|_| TransactionError::Unsafe)?
            || inspected.digest() != package.after_digest
        {
            return Err(TransactionError::Unsafe);
        }
        let receipt = crate::installed::capture_admission_receipt(guard, roots.lock, &stage, entry)
            .map_err(|_| TransactionError::Unsafe)?;
        if receipt.store_relative_path != package.receipt.store_relative_path
            || receipt.bytes != package.receipt.bytes
        {
            return Err(TransactionError::Unsafe);
        }
        let live = format!("packages/{key}");
        let actual_before = match guard.root().stat_at(&key) {
            Ok(stat) if stat.info.kind == FileKind::Directory => {
                crate::txn_target_digest::observe_target(guard.root(), &key)
                    .map_err(|_| TransactionError::Unsafe)?
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => None,
            Ok(_) => return Err(TransactionError::Unsafe),
            Err(error) => return Err(error.into()),
        };
        if actual_before != package.before_digest {
            return Err(TransactionError::Unsafe);
        }
        let receipt_live = format!("packages/{}", receipt.store_relative_path);
        if !allowed.insert(live.clone()) || !allowed.insert(receipt_live.clone()) {
            return Err(TransactionError::Unsafe);
        }
        let observe = |path: &str| {
            crate::txn_target_digest::observe_target(scope, path)
                .map_err(|_| TransactionError::Unsafe)
        };
        let package_stage = format!("packages/{}", package.stage_path);
        let package_backup = format!("packages/.noko-pkg-backup-{id}/{key}");
        let receipt_key = receipt_live
            .strip_prefix("packages/.pkg-admissions/")
            .ok_or(TransactionError::Unsafe)?;
        let receipt_backup =
            format!("packages/.pkg-admissions/.noko-receipt-backup-{id}/{receipt_key}");
        if observe(&package_backup)?.is_some() || observe(&receipt_backup)?.is_some() {
            return Err(TransactionError::Unsafe);
        }
        let live_digest = observe(&live)?;
        let receipt_digest = observe(&receipt_live)?;
        let stage_digest = observe(&package_stage)?.ok_or(TransactionError::Unsafe)?;
        captured.push((
            live,
            receipt_live,
            receipt.bytes,
            live_digest,
            receipt_digest,
            stage_digest,
        ));
    }
    let hash = |bytes: &[u8]| {
        let mut out = String::from("sha256:");
        for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
            let _ = write!(out, "{byte:02x}");
        }
        out
    };
    let before = match roots.read_leaf(roots.name()) {
        Ok(Some(bytes)) => {
            crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
            Some(hash(&bytes))
        }
        Ok(None) => None,
        Err(error) => return Err(error),
    };
    let after = hash(new_lock);
    if roots.selector == pkgtxn::LockSelector::Legacy && before.as_ref() != Some(&after) {
        return Err(TransactionError::Unsafe);
    }
    let receipts = "packages/.pkg-admissions";
    match scope.stat_at(receipts) {
        Ok(stat)
            if stat.info.kind == FileKind::Directory
                && stat.info.uid == noko_fsafe::current_euid()
                && stat.info.mode & 0o7777 == 0o700 => {}
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
            scope.mkdir_at(receipts, 0o700)?;
            guard.root().sync_dir(SyncMode::StandardFsync)?;
        }
        Ok(_) => return Err(TransactionError::Unsafe),
        Err(error) => return Err(error.into()),
    }
    let receipt_stage = format!("{receipts}/.noko-receipt-stage-{id}");
    scope.mkdir_at(&receipt_stage, 0o700)?;
    scope
        .open_dir(receipts)?
        .sync_dir(SyncMode::StandardFsync)?;
    let observe = |path: &str| {
        crate::txn_target_digest::observe_target(scope, path).map_err(|_| TransactionError::Unsafe)
    };
    let mut targets = Vec::new();
    for (live, receipt_live, bytes, live_digest, receipt_digest, stage_digest) in captured {
        let key = live
            .strip_prefix("packages/")
            .ok_or(TransactionError::Unsafe)?;
        let receipt_key = receipt_live
            .strip_prefix("packages/.pkg-admissions/")
            .ok_or(TransactionError::Unsafe)?;
        let receipt_path = format!("{receipt_stage}/{receipt_key}");
        scope.write_atomic(&receipt_path, &bytes, 0o600)?;
        targets.push(pkgtxn::Target {
            kind: pkgtxn::TargetKind::Package,
            before_digest: live_digest,
            after_digest: Some(stage_digest),
            backup_path: format!("packages/.noko-pkg-backup-{id}/{key}"),
            live_path: live,
        });
        targets.push(pkgtxn::Target {
            kind: pkgtxn::TargetKind::Receipt,
            before_digest: receipt_digest,
            after_digest: observe(&receipt_path)?,
            backup_path: format!("{receipts}/.noko-receipt-backup-{id}/{receipt_key}"),
            live_path: receipt_live,
        });
    }
    scope
        .open_dir(&receipt_stage)?
        .sync_dir(SyncMode::StandardFsync)?;
    let mut record = Record {
        transaction_id: id,
        lock_authority: Some(roots.authority()?),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        phase: pkgtxn::Phase::Preparing,
        db_sync_intent: None,
        lock_changed: before.as_ref() != Some(&after),
        before_lock_digest: before,
        after_lock_digest: after,
        targets,
    };
    execute_with_roots(guard, roots, &mut record, &allowed, new_lock)
}

#[cfg(all(test, unix))]
mod tests;

#[cfg(all(test, unix))]
mod root_tests;
