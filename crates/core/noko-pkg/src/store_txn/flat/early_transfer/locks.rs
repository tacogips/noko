//! Prepare administrative lock copies on the lock directory's filesystem.

use super::{Checkpoint, LOCK_LEAF, LockSlot, lock_scratch_prefix};
use crate::{
    lockfile::LockFile,
    pkgtxn::{self, Record},
    store_lock::StoreGuard,
    store_txn::{TransactionError, TransactionRoots, flat::lock_artifact_names},
};
use noko_fsafe::{Container, Identity, OwnerCheck, SyncMode};

pub(in crate::store_txn::flat) fn stage_lock(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    checkpoint: &mut Checkpoint,
    slot: LockSlot,
    bytes: &[u8],
) -> Result<Identity, TransactionError> {
    let (stage, backup) = lock_artifact_names(record);
    let (destination, digest) = match slot {
        LockSlot::Stage => (stage, Some(record.after_lock_digest.as_str())),
        LockSlot::Backup => (backup, record.before_lock_digest.as_deref()),
    };
    require_admin_binding(guard, roots, record)?;
    if Some(pkgtxn::digest(bytes).as_str()) != digest || roots.read_leaf(&destination)?.is_some() {
        return Err(TransactionError::Unsafe);
    }
    LockFile::decode(bytes).map_err(|_| TransactionError::Unsafe)?;

    let admin_path = roots.lock.stable_path()?;
    let prefix = lock_scratch_prefix(&record.transaction_id, slot);
    let container = Container::create(&admin_path, &prefix)?;
    let name = container
        .path()
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(TransactionError::Unsafe)?;
    let scratch = roots.lock.open_dir(name)?;
    let identity = scratch.identity();
    if identity != container.root().identity() || identity.dev != roots.lock.identity().dev {
        return Err(TransactionError::Unsafe);
    }
    require_admin_binding(guard, roots, record)?;
    container.require_identity()?;
    roots.lock.sync_dir(SyncMode::FullBarrier)?;
    // A restart can retire the private container before the inner write has completed.
    checkpoint.record_lock_container(guard, slot, name, identity)?;

    scratch.write_atomic(LOCK_LEAF, bytes, 0o600)?;
    let source = scratch.stat_at(LOCK_LEAF)?;
    let policy = OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    if scratch.read_file_checked(LOCK_LEAF, bytes.len() as u64, &policy)? != bytes
        || scratch.stat_at(LOCK_LEAF)? != source
        || source.info.identity.dev != identity.dev
    {
        return Err(TransactionError::Unsafe);
    }
    scratch.sync_tree(LOCK_LEAF, SyncMode::FullBarrier)?;
    scratch.sync_dir(SyncMode::FullBarrier)?;

    // Bind the inode while it is still privately held, before publishing its sibling name.
    let inode = source.info.identity;
    checkpoint.record_lock_leaf(guard, slot, inode)?;
    require_admin_binding(guard, roots, record)?;
    container.require_identity()?;
    if roots.lock.open_dir(name)?.identity() != identity
        || scratch.stat_at(LOCK_LEAF)? != source
        || roots.read_leaf(&destination)?.is_some()
    {
        return Err(TransactionError::Unsafe);
    }
    roots
        .lock
        .rename_exclusive(&format!("{name}/{LOCK_LEAF}"), &destination)?;
    scratch.sync_dir(SyncMode::FullBarrier)?;
    roots.lock.sync_dir(SyncMode::FullBarrier)?;

    require_admin_binding(guard, roots, record)?;
    if roots.read_leaf(&destination)?.as_deref() != Some(bytes)
        || roots.lock.stat_at(&destination)? != source
        || !scratch.names_at("")?.is_empty()
    {
        return Err(TransactionError::Unsafe);
    }
    container.destroy()?;
    roots.lock.sync_dir(SyncMode::FullBarrier)?;
    Ok(inode)
}

fn require_admin_binding(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
) -> Result<(), TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let authority = record
        .flat_authority
        .as_ref()
        .ok_or(TransactionError::Unsafe)?;
    roots.require_flat_store(guard, authority)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        pkgtxn::{LockSelector, Phase},
        skills::SkillScope,
    };
    use noko_fsafe::Root;

    #[test]
    fn portable_admin_keeps_the_published_staging_inodes() {
        let temporary = tempfile::tempdir().unwrap();
        let base = temporary.path().canonicalize().unwrap();
        let base_root = Root::open(&base, true, None).unwrap();
        base_root.mkdir_at("scope", 0o700).unwrap();
        base_root.mkdir_at("admin", 0o700).unwrap();
        base_root.mkdir_at("unrelated", 0o700).unwrap();
        let scope = base_root.open_dir("scope").unwrap();
        scope.mkdir_at("packages", 0o700).unwrap();
        let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
        let admin = base_root.open_dir("admin").unwrap();
        let unrelated = base_root.open_dir("unrelated").unwrap();
        let project = SkillScope::Project {
            working_directory: &base,
        };
        let roots = TransactionRoots::new(&scope, &admin, LockSelector::Canonical)
            .with_skill_scope(project);
        let old = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
        let new = [b" \n".as_slice(), old].concat();
        admin.write_atomic(roots.name(), old, 0o600).unwrap();
        let selected_inode = admin.stat_at(roots.name()).unwrap().info.identity;

        let (mut record, authorized) = pkgtxn::tests::fixture();
        record.phase = Phase::Preparing;
        record.before_lock_digest = Some(pkgtxn::digest(old));
        record.after_lock_digest = pkgtxn::digest(&new);
        record.lock_authority = Some(roots.authority().unwrap());
        roots
            .bind_flat_authority(&guard, &mut record, &authorized)
            .unwrap();
        let mut checkpoint = Checkpoint::start(&guard, &record, &new).unwrap();
        let wrong = TransactionRoots::new(&scope, &unrelated, LockSelector::Canonical)
            .with_skill_scope(project);
        assert!(
            stage_lock(
                &guard,
                &wrong,
                &record,
                &mut checkpoint,
                LockSlot::Stage,
                &new
            )
            .is_err()
        );
        assert!(unrelated.names_at("").unwrap().is_empty());

        let backup = stage_lock(
            &guard,
            &roots,
            &record,
            &mut checkpoint,
            LockSlot::Backup,
            old,
        )
        .unwrap();
        let stage = stage_lock(
            &guard,
            &roots,
            &record,
            &mut checkpoint,
            LockSlot::Stage,
            &new,
        )
        .unwrap();
        let (stage_name, backup_name) = lock_artifact_names(&record);
        assert_eq!(admin.stat_at(&stage_name).unwrap().info.identity, stage);
        assert_eq!(admin.stat_at(&backup_name).unwrap().info.identity, backup);
        assert_ne!(stage, backup);
        assert_eq!(roots.read_leaf(&stage_name).unwrap().unwrap(), new);
        assert_eq!(roots.read_leaf(&backup_name).unwrap().unwrap(), old);
        assert_eq!(
            admin.stat_at(roots.name()).unwrap().info.identity,
            selected_inode
        );
        assert_eq!(roots.read_leaf(roots.name()).unwrap().unwrap(), old);

        assert!(
            stage_lock(
                &guard,
                &roots,
                &record,
                &mut checkpoint,
                LockSlot::Stage,
                &new
            )
            .is_err()
        );
        assert_eq!(admin.stat_at(&stage_name).unwrap().info.identity, stage);
        assert!(
            admin
                .names_at("")
                .unwrap()
                .iter()
                .all(|name| { !name.starts_with(".noko-flat-lock-build-") })
        );
    }
}
