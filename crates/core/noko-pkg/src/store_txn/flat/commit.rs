//! Staging and committing flat transactions.
use super::*;

pub(in crate::store_txn) struct PrepareHint {
    pub operation: crate::DbSyncOperation,
    pub staged_packages: Vec<crate::PreparedSyncPackage>,
    pub removed_packages: Vec<String>,
}

pub(in crate::store_txn) fn execute(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    writer_stages: Option<&[Identity]>,
) -> Result<(), TransactionError> {
    execute_with_hook_and_hint(
        guard,
        roots,
        record,
        authorized,
        new_lock,
        writer_stages,
        None,
        None,
    )
}

#[cfg(test)]
pub(in crate::store_txn) fn execute_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    writer_stages: Option<&[Identity]>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    execute_with_hook_and_hint(
        guard,
        roots,
        record,
        authorized,
        new_lock,
        writer_stages,
        hook,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub(in crate::store_txn) fn execute_with_hook_and_hint(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    writer_stages: Option<&[Identity]>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
    prepare_hint: Option<&PrepareHint>,
) -> Result<(), TransactionError> {
    if new_lock.len() as u64 > LOCK_LIMIT {
        return Err(TransactionError::Unsafe);
    }
    if record
        .targets
        .iter()
        .all(|target| target.after_digest.is_none())
    {
        let targets = bind_targets(guard, roots, record, authorized)?;
        require_private_live_receipts(&targets)?;
        let mut direct = early_transfer::Checkpoint::start(guard, record, new_lock)?;
        let result = execute_staged(
            guard,
            roots,
            record,
            authorized,
            new_lock,
            (writer_stages, Some(&mut direct)),
            hook,
            prepare_hint,
        );
        if result.is_err()
            && matches!(journal_bytes(guard), Ok(None))
            && matches!(
                crate::txn_journal_io::inspect_preparing_candidate(guard),
                Ok(None)
            )
        {
            early_transfer::recover(guard, roots, authorized)?;
        }
        return result;
    }
    execute_staged(
        guard,
        roots,
        record,
        authorized,
        new_lock,
        (writer_stages, None),
        hook,
        prepare_hint,
    )
}

#[allow(clippy::too_many_arguments)]
pub(super) fn execute_staged(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    staging: (Option<&[Identity]>, Option<&mut early_transfer::Checkpoint>),
    hook: Option<&dyn crate::PackageDbSyncHook>,
    prepare_hint: Option<&PrepareHint>,
) -> Result<(), TransactionError> {
    let (writer_stages, mut checkpoint) = staging;
    check_guard(guard, roots)?;
    if journal_bytes(guard)?.is_some()
        || record.phase != Phase::Preparing
        || record.lock_authority.is_none()
        || record.assembly_retiring()
        || record.target_retirement.is_some()
        || writer_stages.is_some_and(|stages| stages.len() != record.targets.len())
        || hash(new_lock) != record.after_lock_digest
    {
        return Err(TransactionError::Unsafe);
    }
    LockFile::decode(new_lock).map_err(|_| TransactionError::Unsafe)?;
    let targets = bind_targets(guard, roots, record, authorized)?;
    let before = roots.read_selected(record)?;
    if before.as_deref().map(hash) != record.before_lock_digest {
        return Err(TransactionError::Unsafe);
    }
    let mut stages = Vec::with_capacity(targets.len());
    for (index, target) in targets.iter().enumerate() {
        let layout = &target.layout;
        let expected = [
            target.record.before_digest.as_deref(),
            target.record.after_digest.as_deref(),
            None,
            None,
        ];
        let observed = txn_target_io::preflight(layout, target.target_type(), expected)?;
        let stage = observed[1].as_ref().map(|evidence| evidence.identity);
        if writer_stages.is_some_and(|writer| Some(writer[index]) != stage) {
            return Err(TransactionError::Unsafe);
        }
        stages.push(stage.map(ArtifactBinding::from));
        for (leaf, observed) in [(&layout.live, &observed[0]), (&layout.stage, &observed[1])] {
            require_private_receipt(target, leaf, observed.as_ref().map(|entry| entry.identity))?;
        }
        if target.record.after_digest.is_some() {
            layout
                .parent
                .sync_tree(&layout.stage, SyncMode::FullBarrier)?;
            layout.parent.sync_dir(SyncMode::FullBarrier)?;
        }
        layout.require_current_parent()?;
    }
    let (stage_lock, backup_lock) = lock_artifact_names(record);
    let bucket = txn_retirement::bucket_name(&record.transaction_id);
    if roots.read_leaf(&stage_lock)?.is_some()
        || roots.read_leaf(&backup_lock)?.is_some()
        || !matches!(roots.lock.stat_at(&bucket), Err(error) if missing(&error))
        || !retirement_preflight(record, &targets)?
            .iter()
            .all(|(parent, _)| matches!(parent.stat_at(&bucket), Err(error) if missing(&error)))
    {
        return Err(TransactionError::Unsafe);
    }
    if let Some(authority) = &record.assembly {
        assembly::require_ready(guard, &record.transaction_id, authority)?;
    }
    guard.require_current_lock()?;
    let backup_lock_identity = if let Some(before) = &before {
        let identity = if let Some(checkpoint) = checkpoint.as_deref_mut() {
            early_transfer::locks::stage_lock(
                guard,
                roots,
                record,
                checkpoint,
                early_transfer::LockSlot::Backup,
                before,
            )?
        } else {
            roots.lock.write_atomic(&backup_lock, before, 0o600)?;
            checked_lock_artifact(roots, &backup_lock, record.before_lock_digest.as_deref())?
                .ok_or(TransactionError::Unsafe)?
        };
        Some(identity)
    } else {
        None
    };
    let staged_lock = if let Some(checkpoint) = checkpoint.as_deref_mut() {
        early_transfer::locks::stage_lock(
            guard,
            roots,
            record,
            checkpoint,
            early_transfer::LockSlot::Stage,
            new_lock,
        )?
    } else {
        roots.lock.write_atomic(&stage_lock, new_lock, 0o600)?;
        checked_lock_artifact(roots, &stage_lock, Some(record.after_lock_digest.as_str()))?
            .ok_or(TransactionError::Unsafe)?
    };
    roots.lock.sync_dir(SyncMode::FullBarrier)?;
    if roots.read_selected(record)? != before {
        return Err(TransactionError::Unsafe);
    }
    if let Some(authority) = &record.assembly {
        assembly::require_ready(guard, &record.transaction_id, authority)?;
    }
    record
        .flat_authority
        .as_mut()
        .ok_or(TransactionError::Unsafe)?
        .preparation = Some(PreparationAuthority {
        stages,
        staged_lock: staged_lock.into(),
        backup_lock: backup_lock_identity.map(ArtifactBinding::from),
    });
    checked_lock_artifacts(roots, record)?;
    if let Some(hook) = hook {
        let context = build_prepare_context(roots, record, &targets, prepare_hint)?;
        record.db_sync_intent = hook
            .prepare_intent(guard, &context)
            .map_err(TransactionError::DbSync)?;
    }
    persist_journal(guard, record, authorized)?;
    if let Some(checkpoint) = checkpoint {
        checkpoint.handoff(guard, roots, record)?;
    }
    record.phase = Phase::ApplyingTrees;
    record
        .flat_authority
        .as_mut()
        .ok_or(TransactionError::Unsafe)?
        .preparation = None;
    persist_journal(guard, record, authorized)?;
    for target in &targets {
        if target.record.before_digest.is_some() {
            move_verified(
                guard,
                target,
                Location::Live,
                Location::Backup,
                target.record.before_digest.as_deref(),
            )?;
        }
        if target.record.after_digest.is_some() {
            move_verified(
                guard,
                target,
                Location::Stage,
                Location::Live,
                target.record.after_digest.as_deref(),
            )?;
        }
    }
    for target in &targets {
        let live = txn_target_io::observe(
            &target.layout,
            target.target_type(),
            Location::Live,
            target.record.after_digest.as_deref(),
        )?;
        require_private_receipt(
            target,
            &target.layout.live,
            live.as_ref().map(|entry| entry.identity),
        )?;
    }
    if roots.read_selected(record)? != before {
        return Err(TransactionError::Unsafe);
    }
    if record.lock_changed {
        if roots.read_leaf(&stage_lock)?.as_deref() != Some(new_lock) {
            return Err(TransactionError::Unsafe);
        }
        record.phase = Phase::CommittingLock;
        persist_journal(guard, record, authorized)?;
        guard.require_current_lock()?;
        if roots.read_selected(record)? != before {
            return Err(TransactionError::Unsafe);
        }
        roots.lock.rename_at(&stage_lock, roots.name())?;
        roots.lock.sync_dir(SyncMode::FullBarrier)?;
    }
    if let Some(intent) = &record.db_sync_intent {
        let hook = hook.ok_or(TransactionError::Unsafe)?;
        record.phase = Phase::SyncingDb;
        persist_journal(guard, record, authorized)?;
        hook.on_roll_forward(intent)
            .map_err(TransactionError::DbSync)?;
    }
    record.phase = Phase::Committed;
    persist_journal(guard, record, authorized)?;
    retire(guard, roots, record, authorized, &targets)
}

fn build_prepare_context(
    roots: &TransactionRoots<'_>,
    record: &Record,
    targets: &[BoundTarget],
    prepare_hint: Option<&PrepareHint>,
) -> Result<crate::DbSyncPrepareContext, TransactionError> {
    let canonical_store_root = roots.scope.stable_path()?;
    if let Some(hint) = prepare_hint {
        return Ok(crate::DbSyncPrepareContext {
            transaction_id: record.transaction_id.clone(),
            operation: hint.operation,
            canonical_store_root,
            before_lock_digest: record.before_lock_digest.clone(),
            after_lock_digest: record.after_lock_digest.clone(),
            staged_packages: hint.staged_packages.clone(),
            removed_packages: hint.removed_packages.clone(),
        });
    }
    let mut staged_packages = Vec::new();
    let mut removed_packages = Vec::new();
    for target in targets {
        if target.record.kind != TargetKind::Package {
            continue;
        }
        let name = target
            .record
            .live_path
            .strip_prefix("packages/")
            .unwrap_or(&target.record.live_path)
            .to_owned();
        if let Some(after_digest) = &target.record.after_digest {
            staged_packages.push(crate::PreparedSyncPackage {
                name,
                version: None,
                staged_relative_path: target.layout.stage.clone(),
                staged_root_path: target.layout.parent_path.join(&target.layout.stage),
                before_digest: target.record.before_digest.clone(),
                after_digest: after_digest.clone(),
            });
        } else {
            removed_packages.push(name);
        }
    }
    let operation = if staged_packages.is_empty() && !removed_packages.is_empty() {
        crate::DbSyncOperation::Remove
    } else {
        crate::DbSyncOperation::Update
    };
    Ok(crate::DbSyncPrepareContext {
        transaction_id: record.transaction_id.clone(),
        operation,
        canonical_store_root,
        before_lock_digest: record.before_lock_digest.clone(),
        after_lock_digest: record.after_lock_digest.clone(),
        staged_packages,
        removed_packages,
    })
}
