//! Independently reconstruct the authority needed by pending journal recovery.

use super::{JOURNAL, LockSnapshot, StoreError, leaf, missing, snapshot};
use crate::{
    index::package_filesystem_key,
    installed::admission_receipt_path,
    integrity::inspect_pinned_package,
    lockfile::{LockEntry, LockFile},
    manifest::{PackageKind, valid_package_name},
    pkgtxn::{self, Phase, Record, Target, TargetKind},
    skills::{SkillScope, plan_skill_projections},
    store_lock::StoreGuard,
    txn_journal_io,
    txn_skill_paths::logical_skill_path,
    txn_target_layout::resolve_target,
};
use noko_fsafe::{FileKind, Root};
use noko_registry::{IntegrityStatus, PackageKind as RegistryKind};
use std::{
    collections::{BTreeMap, HashSet},
    fmt::Write as _,
};

/// Return exact names admitted by independently verified durable store state.
/// Reading a name from the journal only narrows which proven subjects matter.
pub(super) fn authorize_pending(
    guard: &StoreGuard,
    scope: &Root,
    lockfile_root: &Root,
    skill_scope: SkillScope<'_>,
) -> Result<HashSet<String>, StoreError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let Some(journal) = leaf(guard.root(), JOURNAL)? else {
        let Some(candidate) = txn_journal_io::inspect_preparing_candidate(guard)
            .map_err(|_| StoreError::AmbiguousPackageTransaction)?
        else {
            let Some((record, prospective)) = crate::store_txn::early_preparation_input(guard)
                .map_err(|_| StoreError::AmbiguousPackageTransaction)?
            else {
                return Ok(HashSet::new());
            };
            if record.lock_authority.is_none() {
                return Err(StoreError::AmbiguousPackageTransaction);
            }
            let Some(prospective) = prospective else {
                return Ok(HashSet::new());
            };
            let authorization = authorize_record(
                guard,
                scope,
                lockfile_root,
                skill_scope,
                &record,
                Some(&prospective),
            )?;
            if record
                .targets
                .iter()
                .any(|target| !authorization.contains(&target.live_path))
            {
                return Err(StoreError::AmbiguousPackageTransaction);
            }
            return Ok(authorization);
        };
        let (pending, claimed) = pkgtxn::inspect(&candidate.bytes)
            .map_err(|_| StoreError::AmbiguousPackageTransaction)?;
        if pending.phase != Phase::Preparing
            || pending.assembly_retiring()
            || pending.target_retirement.is_some()
        {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        let authorized =
            authorize_record(guard, scope, lockfile_root, skill_scope, &pending, None)?;
        if !claimed.is_subset(&authorized) {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        txn_journal_io::verify_preparing_candidate(guard, &candidate)
            .map_err(|_| StoreError::Changed)?;
        guard.require_current_lock()?;
        return Ok(authorized);
    };
    if journal.stat.info.uid != noko_fsafe::current_euid()
        || journal.stat.info.mode & 0o7777 != 0o600
    {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    let (pending, _) =
        pkgtxn::inspect(&journal.bytes).map_err(|_| StoreError::AmbiguousPackageTransaction)?;
    let authorization = authorize_record(guard, scope, lockfile_root, skill_scope, &pending, None)?;
    if leaf(guard.root(), JOURNAL)?.as_ref() != Some(&journal) {
        return Err(StoreError::Changed);
    }
    guard.require_current_lock()?;
    Ok(authorization)
}

/// Verify a candidate against the pinned store, lock evidence, and package recipes.
/// The caller must retain and recheck the identity of the record's backing file.
fn authorize_record(
    guard: &StoreGuard,
    scope: &Root,
    lockfile_root: &Root,
    skill_scope: SkillScope<'_>,
    pending: &Record,
    prospective: Option<&str>,
) -> Result<HashSet<String>, StoreError> {
    if let Some(authority) = &pending.lock_authority
        && lockfile_root.stable_path()?.to_str() != Some(authority.root.as_str())
    {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    let authority = pending
        .flat_authority
        .as_ref()
        .ok_or(StoreError::AmbiguousPackageTransaction)?;
    crate::store_txn::TransactionRoots::new(scope, lockfile_root)
        .with_skill_scope(skill_scope)
        .require_flat_store(guard, authority)
        .map_err(|_| StoreError::AmbiguousPackageTransaction)?;
    let observed = snapshot(lockfile_root)?;
    let mut locks = proven_locks(lockfile_root, &observed, pending)?;
    if let Some(prospective) = prospective {
        let bytes = prospective.as_bytes();
        if raw_digest(bytes) != pending.after_lock_digest {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        locks.push(LockFile::decode(bytes)?);
    }
    let mut selections = BTreeMap::<String, Vec<LockEntry>>::new();
    for lock in locks {
        for entry in lock.packages.into_values() {
            if !valid_package_name(&entry.name) || entry.trusted_digest().is_err() {
                continue;
            }
            let key = package_filesystem_key(&entry.name);
            selections.entry(key).or_default().push(entry);
        }
    }
    let paths_for = |kind: TargetKind| {
        pending
            .targets
            .iter()
            .filter(|target| target.kind == kind)
            .map(|target| target.live_path.as_str())
            .collect::<HashSet<_>>()
    };
    let package_paths = paths_for(TargetKind::Package);
    let receipt_paths = paths_for(TargetKind::Receipt);
    let skill_paths = paths_for(TargetKind::Skill);
    let assembly_recipe = if skill_paths.is_empty() {
        None
    } else {
        crate::store_txn::open_package_recipe(guard, pending)
            .map_err(|_| StoreError::AmbiguousPackageTransaction)?
    };
    let mut authorized = HashSet::new();
    let mut projected = HashSet::new();
    for (key, entries) in selections {
        let live = format!("packages/{key}");
        if package_paths.contains(live.as_str()) {
            if !skill_paths.is_empty() {
                authorize_skills(
                    scope,
                    &pending.transaction_id,
                    &key,
                    &entries,
                    assembly_recipe.as_ref(),
                    skill_scope,
                    &mut projected,
                )?;
            }
            authorized.insert(live);
            let entry = entries
                .first()
                .ok_or(StoreError::AmbiguousPackageTransaction)?;
            let receipt = format!("packages/{}", admission_receipt_path(&entry.name)?);
            if receipt_paths.contains(receipt.as_str()) {
                authorized.insert(receipt);
            }
        }
    }
    authorized.extend(
        projected
            .into_iter()
            .filter(|path| skill_paths.contains(path.as_str())),
    );
    if snapshot(lockfile_root)? != observed {
        return Err(StoreError::Changed);
    }
    guard.require_current_lock()?;
    Ok(authorized)
}

fn proven_locks(
    lockfile_root: &Root,
    selected: &LockSnapshot,
    pending: &Record,
) -> Result<Vec<LockFile>, StoreError> {
    let before = pending.before_lock_digest.as_deref();
    let after = pending.after_lock_digest.as_str();
    let mut proven = Vec::new();
    if let Some(bytes) = selected.canonical_bytes.as_deref() {
        let hash = raw_digest(bytes);
        if Some(hash.as_str()) != before && hash != after {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        proven.push(LockFile::decode(bytes)?);
    } else if before.is_some() {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    for (name, expected) in [
        (
            format!(".noko-lock-backup-{}.json", pending.transaction_id),
            before,
        ),
        (
            format!(".noko-lock-stage-{}.json", pending.transaction_id),
            Some(after),
        ),
    ] {
        let Some(evidence) = leaf(lockfile_root, &name)? else {
            continue;
        };
        if evidence.stat.info.uid != noko_fsafe::current_euid()
            || evidence.stat.info.mode & 0o7777 != 0o600
            || Some(raw_digest(&evidence.bytes).as_str()) != expected
        {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        proven.push(LockFile::decode(&evidence.bytes)?);
    }
    Ok(proven)
}

fn authorize_skills(
    scope: &Root,
    id: &str,
    key: &str,
    entries: &[LockEntry],
    assembly_recipe: Option<&Root>,
    skill_scope: SkillScope<'_>,
    authorized: &mut HashSet<String>,
) -> Result<(), StoreError> {
    let live = format!("packages/{key}");
    let allowed = HashSet::from([live.clone()]);
    let target = Target {
        kind: TargetKind::Package,
        live_path: live,
        backup_path: format!("packages/.noko-pkg-backup-{id}/{key}"),
        before_digest: None,
        after_digest: None,
    };
    let layout = resolve_target(scope, None, id, &target, &allowed)
        .map_err(|_| StoreError::AmbiguousPackageTransaction)?;
    let mut candidates = Vec::new();
    for name in [&layout.live, &layout.stage, &layout.backup, &layout.discard] {
        if let Some(package) = exact_dir(&layout.parent, name)? {
            candidates.push(package);
        }
    }
    if let Some(assembly) = assembly_recipe
        && let Some(recipe) = exact_dir(assembly, key)?
    {
        candidates.push(recipe);
    }
    for package in candidates {
        let Ok(inspection) = inspect_pinned_package(&package) else {
            continue;
        };
        if !entries.iter().any(|entry| {
            entry.trusted_digest().is_ok_and(|digest| {
                inspection.registry_view(Some(digest)).is_ok_and(|view| {
                    view.integrity == IntegrityStatus::Verified
                        && view.name == entry.name
                        && Some(view.version.as_str()) == entry.version.as_deref()
                        && matches!(
                            (entry.kind, view.kind),
                            (
                                PackageKind::Workflow,
                                RegistryKind::Workflow | RegistryKind::Combined
                            ) | (PackageKind::Plugin, RegistryKind::Plugin)
                        )
                })
            })
        }) {
            continue;
        }
        if let Some((_, manifest)) = &inspection.manifests().workflow {
            for plan in plan_skill_projections(&package, manifest, skill_scope)? {
                let (logical, kind) = logical_skill_path(skill_scope, plan.destination())
                    .map_err(|_| StoreError::AmbiguousPackageTransaction)?;
                if kind != plan.kind() {
                    return Err(StoreError::AmbiguousPackageTransaction);
                }
                authorized.insert(logical);
            }
        }
    }
    Ok(())
}

fn exact_dir(parent: &Root, name: &str) -> Result<Option<Root>, StoreError> {
    let stat = match parent.stat_at(name) {
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(error.into()),
        Ok(stat) => stat,
    };
    if stat.info.kind != FileKind::Directory
        || !parent.names_at("")?.iter().any(|entry| entry == name)
    {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    let directory = parent.open_dir(name)?;
    if directory.identity() != stat.info.identity {
        return Err(StoreError::Changed);
    }
    Ok(Some(directory))
}

pub(super) fn raw_digest(bytes: &[u8]) -> String {
    let mut value = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        write!(&mut value, "{byte:02x}").expect("writing to String cannot fail");
    }
    value
}
