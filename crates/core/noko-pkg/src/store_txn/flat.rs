//! Transactions whose physical targets and recovery artifacts are exact siblings.

pub(super) mod assembly;
mod commit;
mod early_transfer;
mod preparation;
mod prepare;
mod terminal;
pub(super) use commit::PrepareHint;
pub(super) use commit::execute;
use commit::execute_staged;
#[cfg(test)]
pub(super) use commit::execute_with_hook;
pub(super) use commit::execute_with_hook_and_hint;
pub(crate) use early_transfer::authorization_input as early_preparation_input;
pub(super) use prepare::publish_batch;
pub(super) use prepare::publish_batch_with_hook;

use super::{
    TransactionError, TransactionRoots, persist_journal,
    roots::{directory_binding, persistent_lock_binding},
    sweep_journal_temps,
};
use crate::{
    lockfile::{LOCK_LIMIT, LockFile},
    pkgtxn::{
        self, ArtifactBinding, FlatAuthority, JOURNAL_NAME, Phase, PreparationAuthority, Record,
        Target, TargetKind,
    },
    pkgtxn_recover::{self, Observation, Recovery, RollbackAction},
    store_lock::StoreGuard,
    txn_retirement::{self, Artifact, Retirement, Role},
    txn_target_digest::observe_target,
    txn_target_io::{self, Artifact as Location, TargetType},
    txn_target_layout::{TargetLayout, resolve_target},
};
use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::{
    collections::{BTreeMap, HashSet},
    fmt::Write as _,
    path::PathBuf,
};

pub(super) struct BoundTarget {
    record: Target,
    layout: TargetLayout,
}

impl BoundTarget {
    fn target_type(&self) -> TargetType {
        match self.record.kind {
            TargetKind::Package => TargetType::Package,
            TargetKind::Receipt => TargetType::Receipt,
            TargetKind::Skill if self.layout.kind == FileKind::Directory => {
                TargetType::SkillDirectory
            }
            TargetKind::Skill => TargetType::SkillFile,
        }
    }
}

struct Seen {
    stat: StatInfo,
    digest: String,
}

fn seen(parent: &Root, leaf: &str, kind: FileKind) -> Result<Option<Seen>, TransactionError> {
    let stat = match parent.stat_at(leaf) {
        Ok(stat) if stat.info.kind == kind => Some(stat),
        Ok(_) => return Err(TransactionError::Unsafe),
        Err(error) if missing(&error) => None,
        Err(error) => return Err(error.into()),
    };
    let observed = observe_target(parent, leaf)?;
    match (stat, observed) {
        (Some(stat), Some(digest)) if parent.stat_at(leaf)? == stat => {
            Ok(Some(Seen { stat, digest }))
        }
        (None, None) => Ok(None),
        _ => Err(TransactionError::Unsafe),
    }
}

fn digest_of(seen: &Option<Seen>) -> Option<&str> {
    seen.as_ref().map(|entry| entry.digest.as_str())
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}

fn hash(bytes: &[u8]) -> String {
    let mut digest = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        write!(digest, "{byte:02x}").expect("writing to a String cannot fail");
    }
    digest
}

fn check_guard(guard: &StoreGuard, roots: &TransactionRoots<'_>) -> Result<(), TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    roots.require_selected()?;
    if roots.scope.open_dir("packages")?.identity() != guard.root().identity() {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}

fn resolve_targets(
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<Vec<BoundTarget>, TransactionError> {
    roots.validate(record)?;
    pkgtxn::validate(record, authorized)?;
    let mut physical_entries = HashSet::new();
    let mut physical_paths = HashSet::new();
    let mut checked = Vec::with_capacity(record.targets.len());
    for target in &record.targets {
        let layout = resolve_target(
            roots.scope,
            roots.skill_scope,
            &record.transaction_id,
            target,
            authorized,
        )?;
        for leaf in [&layout.live, &layout.stage, &layout.backup, &layout.discard] {
            if !noko_fsafe::valid_component(leaf.as_bytes())
                || !physical_entries.insert((
                    layout.parent.identity().dev,
                    layout.parent.identity().ino,
                    leaf.clone(),
                ))
            {
                return Err(TransactionError::Unsafe);
            }
        }
        for leaf in [&layout.live, &layout.stage, &layout.backup, &layout.discard] {
            if !physical_paths.insert(layout.parent_path.join(leaf)) {
                return Err(TransactionError::Unsafe);
            }
        }
        checked.push(BoundTarget {
            record: target.clone(),
            layout,
        });
    }
    require_disjoint_paths(&physical_paths)?;
    Ok(checked)
}

fn require_disjoint_paths(paths: &HashSet<PathBuf>) -> Result<(), TransactionError> {
    let nfc = icu_normalizer::ComposingNormalizer::new_nfc();
    let mut portable = HashSet::with_capacity(paths.len());
    for path in paths {
        let text = path.to_str().ok_or(TransactionError::Unsafe)?;
        if !portable.insert(PathBuf::from(nfc.normalize(text).to_lowercase())) {
            return Err(TransactionError::Unsafe);
        }
    }
    if portable.iter().any(|path| {
        path.ancestors()
            .skip(1)
            .any(|ancestor| portable.contains(ancestor))
    }) {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}

pub(super) fn prepare_authority(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &mut Record,
    authorized: &HashSet<String>,
) -> Result<Vec<BoundTarget>, TransactionError> {
    if roots.skill_scope.is_none()
        || record.flat_authority.is_some()
        || record.phase != Phase::Preparing
    {
        return Err(TransactionError::Unsafe);
    }
    check_guard(guard, roots)?;
    let targets = resolve_targets(roots, record, authorized)?;
    let target_parents = targets
        .iter()
        .map(|target| directory_binding(&target.layout.parent))
        .collect::<Result<Vec<_>, _>>()?;
    record.flat_authority = Some(FlatAuthority {
        scope: directory_binding(roots.scope)?,
        lock: directory_binding(roots.lock)?,
        persistent_lock: persistent_lock_binding(guard)?,
        target_parents,
        preparation: None,
    });
    roots.validate(record)?;
    pkgtxn::validate(record, authorized)?;
    Ok(targets)
}

fn bind_targets(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<Vec<BoundTarget>, TransactionError> {
    let authority = record
        .flat_authority
        .as_ref()
        .ok_or(TransactionError::Unsafe)?;
    roots.require_flat_store(guard, authority)?;
    let targets = resolve_targets(roots, record, authorized)?;
    for (target, expected) in targets.iter().zip(&authority.target_parents) {
        if directory_binding(&target.layout.parent)? != *expected {
            return Err(TransactionError::Unsafe);
        }
        target.layout.require_current_parent()?;
    }
    Ok(targets)
}

fn require_private_receipt(
    target: &BoundTarget,
    leaf: &str,
    evidence: Option<Identity>,
) -> Result<(), TransactionError> {
    if target.record.kind != TargetKind::Receipt || evidence.is_none() {
        return Ok(());
    }
    let info = target.layout.parent.stat_at(leaf)?.info;
    if Some(info.identity) != evidence
        || info.kind != FileKind::Regular
        || info.mode & 0o7777 != 0o600
        || info.nlink != 1
        || info.uid != noko_fsafe::current_euid()
    {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}

fn require_private_live_receipts(targets: &[BoundTarget]) -> Result<(), TransactionError> {
    for target in targets
        .iter()
        .filter(|target| target.record.kind == TargetKind::Receipt)
    {
        let evidence = txn_target_io::observe(
            &target.layout,
            target.target_type(),
            Location::Live,
            target.record.before_digest.as_deref(),
        )?;
        require_private_receipt(
            target,
            &target.layout.live,
            evidence.as_ref().map(|entry| entry.identity),
        )?;
    }
    Ok(())
}

fn classify(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    targets: &[BoundTarget],
) -> Result<Recovery, TransactionError> {
    check_guard(guard, roots)?;
    let before = roots.read_selected(record)?.as_deref().map(hash);
    let mut observations = Vec::with_capacity(targets.len());
    for target in targets {
        let layout = &target.layout;
        layout.require_current_parent()?;
        let checked = |leaf, location| -> Result<Option<String>, TransactionError> {
            let observed = seen(&layout.parent, leaf, layout.kind)?;
            let verified = txn_target_io::observe(
                layout,
                target.target_type(),
                location,
                digest_of(&observed),
            )?;
            if verified.as_ref().map(|entry| entry.identity)
                != observed.as_ref().map(|entry| entry.stat.info.identity)
            {
                return Err(TransactionError::Unsafe);
            }
            require_private_receipt(target, leaf, verified.as_ref().map(|entry| entry.identity))?;
            Ok(verified.map(|entry| entry.digest))
        };
        observations.push(Observation {
            live: checked(&layout.live, Location::Live)?,
            backup: checked(&layout.backup, Location::Backup)?,
        });
        layout.require_current_parent()?;
    }
    guard.require_current_lock()?;
    Ok(pkgtxn_recover::classify(
        record,
        authorized,
        before.as_deref(),
        &observations,
    )?)
}

fn require_artifact(
    root: &Root,
    leaf: &str,
    kind: FileKind,
    expected: Option<&str>,
) -> Result<Option<Identity>, TransactionError> {
    let present = seen(root, leaf, kind)?;
    if present.is_some() && digest_of(&present) != expected {
        return Err(TransactionError::Unsafe);
    }
    Ok(present.map(|entry| entry.stat.info.identity))
}

type GroupedArtifacts<'a> = BTreeMap<PathBuf, (&'a Root, Vec<Artifact<'a>>)>;

fn retirement_preflight<'a>(
    record: &Record,
    targets: &'a [BoundTarget],
) -> Result<Vec<(&'a Root, Retirement)>, TransactionError> {
    let mut groups = GroupedArtifacts::new();
    for (index, target) in targets.iter().enumerate() {
        let layout = &target.layout;
        layout.require_current_parent()?;
        let artifacts = &mut groups
            .entry(layout.parent_path.clone())
            .or_insert_with(|| (&layout.parent, Vec::new()))
            .1;
        for (role, location, leaf, expected) in [
            (
                Role::Stage,
                Location::Stage,
                layout.stage.as_str(),
                target.record.after_digest.as_deref(),
            ),
            (
                Role::Backup,
                Location::Backup,
                layout.backup.as_str(),
                target.record.before_digest.as_deref(),
            ),
            (
                Role::Discard,
                Location::Discard,
                layout.discard.as_str(),
                target.record.after_digest.as_deref(),
            ),
        ] {
            let verified = require_artifact(&layout.parent, leaf, layout.kind, expected)?;
            let actual = txn_target_io::observe(
                layout,
                target.target_type(),
                location,
                verified.and(expected),
            )?;
            if actual.as_ref().map(|entry| entry.identity) != verified {
                return Err(TransactionError::Unsafe);
            }
            if location == Location::Stage {
                preparation::require_stage(record, index, verified)?;
            }
            require_private_receipt(target, leaf, verified)?;
            // A role without a digest could never own a retirement slot.
            if expected.is_some() {
                artifacts.push(Artifact {
                    role,
                    original: leaf,
                    kind: layout.kind,
                    verified,
                });
            }
        }
    }
    let mut plans = Vec::new();
    for (_, (parent, artifacts)) in groups {
        plans.push((
            parent,
            txn_retirement::preflight(parent, &record.transaction_id, &artifacts)?,
        ));
    }
    Ok(plans)
}

fn checked_lock_artifact(
    roots: &TransactionRoots<'_>,
    leaf: &str,
    expected: Option<&str>,
) -> Result<Option<Identity>, TransactionError> {
    let verified = require_artifact(roots.lock, leaf, FileKind::Regular, expected)?;
    if let Some(bytes) = roots.read_leaf(leaf)? {
        if Some(hash(&bytes).as_str()) != expected || verified.is_none() {
            return Err(TransactionError::Unsafe);
        }
        LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
    } else if verified.is_some() {
        return Err(TransactionError::Unsafe);
    }
    Ok(verified)
}

fn move_verified(
    guard: &StoreGuard,
    target: &BoundTarget,
    from: Location,
    to: Location,
    expected: Option<&str>,
) -> Result<(), TransactionError> {
    guard.require_current_lock()?;
    let layout = &target.layout;
    let kind = target.target_type();
    let source =
        txn_target_io::observe(layout, kind, from, expected)?.ok_or(TransactionError::Unsafe)?;
    guard.require_current_lock()?;
    let leaf_for = |location| match location {
        Location::Live => &layout.live,
        Location::Stage => &layout.stage,
        Location::Backup => &layout.backup,
        Location::Discard => &layout.discard,
    };
    require_private_receipt(target, leaf_for(from), Some(source.identity))?;
    let moved = txn_target_io::transition(layout, kind, &source, to)?;
    require_private_receipt(target, leaf_for(to), Some(moved.identity))?;
    Ok(())
}

fn journal_bytes(guard: &StoreGuard) -> Result<Option<Vec<u8>>, TransactionError> {
    let stat = match guard.root().stat_at(JOURNAL_NAME) {
        Ok(stat) => stat,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if stat.info.kind != FileKind::Regular
        || stat.info.uid != noko_fsafe::current_euid()
        || stat.info.mode & 0o7777 != 0o600
        || stat.info.nlink != 1
        || !guard
            .root()
            .names_at("")?
            .iter()
            .any(|name| name == JOURNAL_NAME)
    {
        return Err(TransactionError::Unsafe);
    }
    let mut checked = crate::checked_file::CheckedFile::open(guard.root(), JOURNAL_NAME, stat)?;
    use std::io::Read as _;
    const MAX: u64 = 16 * 1024 * 1024;
    if checked.size() > MAX {
        return Err(TransactionError::Unsafe);
    }
    let mut bytes = Vec::with_capacity(checked.size() as usize);
    (&mut checked.file).take(MAX + 1).read_to_end(&mut bytes)?;
    checked.verify(guard.root(), JOURNAL_NAME)?;
    if bytes.len() as u64 != checked.size() {
        return Err(TransactionError::Unsafe);
    }
    Ok(Some(bytes))
}

fn require_journal(
    guard: &StoreGuard,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    let bytes = journal_bytes(guard)?.ok_or(TransactionError::Unsafe)?;
    if pkgtxn::decode(&bytes, authorized)? != *record {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}

fn lock_artifact_names(record: &Record) -> (String, String) {
    (
        format!(".noko-lock-stage-{}.json", record.transaction_id),
        format!(".noko-lock-backup-{}.json", record.transaction_id),
    )
}

fn checked_lock_artifacts(
    roots: &TransactionRoots<'_>,
    record: &Record,
) -> Result<[Option<Identity>; 2], TransactionError> {
    let (stage, backup) = lock_artifact_names(record);
    let identity = [
        checked_lock_artifact(roots, &stage, Some(record.after_lock_digest.as_str()))?,
        checked_lock_artifact(roots, &backup, record.before_lock_digest.as_deref())?,
    ];
    preparation::require_locks(record, identity)?;
    Ok(identity)
}

fn retire(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
    targets: &[BoundTarget],
) -> Result<(), TransactionError> {
    if let Recovery::RollBack(actions) = classify(guard, roots, record, authorized, targets)?
        && actions.iter().any(|action| *action != RollbackAction::None)
    {
        return Err(TransactionError::Unsafe);
    }
    let lock_identity = checked_lock_artifacts(roots, record)?;
    let mut retirement = retirement_preflight(record, targets)?;
    require_journal(guard, record, authorized)?;
    let checkpoint = if let Some(seals) = &record.target_retirement {
        txn_retirement::require_seals(retirement.iter().map(|(_, plan)| plan), seals)?;
        None
    } else {
        let mut checkpoint = record.clone();
        checkpoint.target_retirement = Some(txn_retirement::capture_seals(
            retirement.iter().map(|(_, plan)| plan),
        )?);
        persist_journal(guard, &checkpoint, authorized)?;
        Some(checkpoint)
    };
    let record = checkpoint.as_ref().unwrap_or(record);
    require_journal(guard, record, authorized)?;
    for (root, planned) in &mut retirement {
        guard.require_current_lock()?;
        planned.move_verified(root)?;
    }
    for (root, planned) in retirement {
        guard.require_current_lock()?;
        planned.sweep(root)?;
    }
    if lock_identity != checked_lock_artifacts(roots, record)? {
        return Err(TransactionError::Unsafe);
    }
    if let Some(authority) = &record.assembly {
        assembly::require_ready(guard, &record.transaction_id, authority)?;
        let mut settled = record.clone();
        settled
            .assembly
            .as_mut()
            .ok_or(TransactionError::Unsafe)?
            .retiring = true;
        require_journal(guard, record, authorized)?;
        persist_journal(guard, &settled, authorized)?;
        finish_retirement(guard, roots, &settled, authorized)
    } else {
        finish_retirement(guard, roots, record, authorized)
    }
}

/// Finish only independently verified scratch and lock artifacts after every
/// physical payload target has settled. The reopen path proves this read-only.
fn finish_retirement(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    let flat = record
        .flat_authority
        .as_ref()
        .ok_or(TransactionError::Unsafe)?;
    roots.require_flat_store(guard, flat)?;
    require_journal(guard, record, authorized)?;
    let (stage_lock, backup_lock) = lock_artifact_names(record);
    let lock_artifacts = [
        (stage_lock.as_str(), Some(record.after_lock_digest.as_str())),
        (backup_lock.as_str(), record.before_lock_digest.as_deref()),
    ];
    let checked = checked_lock_artifacts(roots, record)?;
    if record.assembly_retiring() {
        assembly::finish(guard, record)?;
    }
    assembly::require_absent(guard, record)?;
    sweep_journal_temps(guard)?;
    // Keep the independently checked lock evidence until every target and
    // assembly input is retired.
    for ((leaf, digest), original) in lock_artifacts.into_iter().zip(checked).rev() {
        guard.require_current_lock()?;
        roots.validate(record)?;
        if checked_lock_artifact(roots, leaf, digest)? != original {
            return Err(TransactionError::Unsafe);
        }
        if let Some(identity) = original {
            if roots.lock.stat_at(leaf)?.info.identity != identity {
                return Err(TransactionError::Unsafe);
            }
            roots.lock.unlink_at(leaf)?;
        }
        roots.lock.sync_dir(SyncMode::FullBarrier)?;
    }
    guard.require_current_lock()?;
    require_journal(guard, record, authorized)?;
    assembly::require_absent(guard, record)?;
    guard.root().unlink_at(JOURNAL_NAME)?;
    guard.root().sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

fn promote_preparing_candidate(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<Option<Vec<u8>>, TransactionError> {
    let Some(candidate) = crate::txn_journal_io::inspect_preparing_candidate(guard)? else {
        return Ok(None);
    };
    let (record, claimed) = pkgtxn::inspect(&candidate.bytes)?;
    verify_recovery_authority(&record, hook)?;
    if record.phase != Phase::Preparing
        || record
            .flat_authority
            .as_ref()
            .and_then(|flat| flat.preparation.as_ref())
            .is_none()
        || record.lock_authority.is_none()
        || record.assembly_retiring()
        || record.target_retirement.is_some()
        || !claimed.is_subset(authorized)
    {
        return Err(TransactionError::Unsafe);
    }
    if let Some(authority) = &record.assembly {
        assembly::require_ready(guard, &record.transaction_id, authority)?;
    }
    let targets = bind_targets(guard, roots, &record, authorized)?;
    preparation::require_unmoved_targets(&targets)?;
    let recovery = classify(guard, roots, &record, authorized, &targets)?;
    if !matches!(
        recovery,
        Recovery::RollBack(ref actions)
            if actions.iter().all(|action| *action == RollbackAction::None)
    ) {
        return Err(TransactionError::Unsafe);
    }
    checked_lock_artifacts(roots, &record)?;
    let retirement = retirement_preflight(&record, &targets)?;
    txn_retirement::capture_seals(retirement.iter().map(|(_, plan)| plan))?;
    guard.require_current_lock()?;
    early_transfer::verify_candidate(guard, roots, &record)?;
    crate::txn_journal_io::promote_preparing_candidate(guard, &candidate)?;
    Ok(Some(candidate.bytes))
}

fn verify_recovery_authority(
    record: &Record,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    if let Some(intent) = &record.db_sync_intent {
        hook.ok_or(TransactionError::Unsafe)?
            .verify_recovery_authority(intent)
            .map_err(TransactionError::DbSync)?;
    }
    Ok(())
}

pub(super) fn recover(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    recover_with_hook(guard, roots, authorized, None)
}

pub(super) fn recover_with_hook(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    authorized: &HashSet<String>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    check_guard(guard, roots)?;
    let bytes = match journal_bytes(guard)? {
        Some(bytes) => bytes,
        None => match promote_preparing_candidate(guard, roots, authorized, hook)? {
            Some(bytes) => bytes,
            None => {
                early_transfer::recover(guard, roots, authorized)?;
                return sweep_journal_temps(guard);
            }
        },
    };
    let (mut record, claimed) = pkgtxn::inspect(&bytes)?;
    verify_recovery_authority(&record, hook)?;
    early_transfer::recover_handoff(guard, roots, &record, authorized)?;
    if let Some(authority) = record
        .assembly
        .as_ref()
        .filter(|authority| !authority.retiring)
    {
        assembly::require_ready(guard, &record.transaction_id, authority)?;
    }
    if record.assembly_retiring() || !claimed.is_subset(authorized) {
        return terminal::clear(guard, roots, &record, &claimed, authorized, hook);
    }
    let targets = bind_targets(guard, roots, &record, authorized)?;
    let recovery = classify(guard, roots, &record, authorized, &targets)?;
    let (_, backup_lock) = lock_artifact_names(&record);
    checked_lock_artifacts(roots, &record)?;
    let retirement = retirement_preflight(&record, &targets)?;
    let plans = retirement.iter().map(|(_, plan)| plan);
    if let Some(seals) = &record.target_retirement {
        if let Recovery::RollBack(actions) = &recovery
            && actions.iter().any(|action| *action != RollbackAction::None)
        {
            return Err(TransactionError::Unsafe);
        }
        txn_retirement::require_seals(plans, seals)?;
    } else {
        // Before the checkpoint no retirement bucket may have been created.
        txn_retirement::capture_seals(plans)?;
    }
    require_journal(guard, &record, authorized)?;
    let forward = matches!(&recovery, Recovery::RollForward);
    match recovery {
        Recovery::RollForward => roots.lock.sync_dir(SyncMode::FullBarrier)?,
        Recovery::RollBack(actions) => {
            if actions.iter().any(|action| *action != RollbackAction::None)
                && record.before_lock_digest.is_some()
                && roots.read_leaf(&backup_lock)?.is_none()
            {
                return Err(TransactionError::Unsafe);
            }
            // Check discard availability across every target before the first move.
            for (target, action) in targets.iter().zip(&actions) {
                if matches!(
                    action,
                    RollbackAction::Vacate | RollbackAction::VacateThenRestore
                ) && seen(
                    &target.layout.parent,
                    &target.layout.discard,
                    target.layout.kind,
                )?
                .is_some()
                {
                    return Err(TransactionError::Unsafe);
                }
            }
            for (target, action) in targets.iter().zip(actions).rev() {
                if matches!(
                    action,
                    RollbackAction::Vacate | RollbackAction::VacateThenRestore
                ) {
                    move_verified(
                        guard,
                        target,
                        Location::Live,
                        Location::Discard,
                        target.record.after_digest.as_deref(),
                    )?;
                }
                if matches!(
                    action,
                    RollbackAction::Restore | RollbackAction::VacateThenRestore
                ) {
                    move_verified(
                        guard,
                        target,
                        Location::Backup,
                        Location::Live,
                        target.record.before_digest.as_deref(),
                    )?;
                }
            }
        }
    }
    if let Some(intent) = &record.db_sync_intent {
        let hook = hook.ok_or(TransactionError::Unsafe)?;
        if forward {
            hook.on_roll_forward(intent)
        } else {
            hook.on_roll_back(intent)
        }
        .map_err(TransactionError::DbSync)?;
        if forward && record.phase != Phase::Committed {
            record.phase = Phase::Committed;
            persist_journal(guard, &record, authorized)?;
        }
    }
    retire(guard, roots, &record, authorized, &targets)
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod retirement_tests;
