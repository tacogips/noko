//! Independently reconstruct the authority needed by pending journal recovery.

use super::{JOURNAL, LeafEvidence, LockSnapshot, StoreError, leaf, missing, snapshot};
use crate::{
    index::package_filesystem_key,
    installed::admission_receipt_path,
    integrity::inspect_pinned_package,
    lockfile::{LOCKFILE_NAMES, LockEntry, LockFile},
    manifest::{PackageKind, valid_package_name},
    pkgtxn::{self, LockSelector, Phase, Record, Target, TargetKind},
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
) -> Result<(LockSelector, HashSet<String>), StoreError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let Some(journal) = leaf(guard.root(), JOURNAL)? else {
        let Some(candidate) = txn_journal_io::inspect_preparing_candidate(guard)
            .map_err(|_| StoreError::AmbiguousPackageTransaction)?
        else {
            let Some((record, prospective)) = crate::store_txn::early_preparation_input(guard)
                .map_err(|_| StoreError::AmbiguousPackageTransaction)?
            else {
                return Ok((LockSelector::Canonical, HashSet::new()));
            };
            let selector = record
                .lock_authority
                .as_ref()
                .ok_or(StoreError::AmbiguousPackageTransaction)?
                .selector;
            let Some(prospective) = prospective else {
                return Ok((selector, HashSet::new()));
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
                .any(|target| !authorization.1.contains(&target.live_path))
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
        let (selector, authorized) =
            authorize_record(guard, scope, lockfile_root, skill_scope, &pending, None)?;
        if !claimed.is_subset(&authorized) {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        txn_journal_io::verify_preparing_candidate(guard, &candidate)
            .map_err(|_| StoreError::Changed)?;
        guard.require_current_lock()?;
        return Ok((selector, authorized));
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
) -> Result<(LockSelector, HashSet<String>), StoreError> {
    let selector = if let Some(authority) = &pending.lock_authority {
        if lockfile_root.stable_path()?.to_str() != Some(authority.root.as_str()) {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        authority.selector
    } else {
        LockSelector::Canonical
    };
    let authority = pending
        .flat_authority
        .as_ref()
        .ok_or(StoreError::AmbiguousPackageTransaction)?;
    crate::store_txn::TransactionRoots::new(scope, lockfile_root, selector)
        .with_skill_scope(skill_scope)
        .require_flat_store(guard, authority)
        .map_err(|_| StoreError::AmbiguousPackageTransaction)?;
    let observed = snapshot(lockfile_root)?;
    let legacy_source = pending
        .lock_authority
        .as_ref()
        .and_then(|authority| authority.legacy_source_digest.as_ref());
    let check_legacy = selector == LockSelector::Canonical && pending.before_lock_digest.is_none();
    let legacy = if check_legacy {
        leaf(lockfile_root, LOCKFILE_NAMES[1])?
    } else {
        None
    };
    if legacy_source
        != legacy
            .as_ref()
            .map(|evidence| raw_digest(&evidence.bytes))
            .as_ref()
    {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    let mut locks = proven_locks(lockfile_root, &observed, pending, selector, legacy.as_ref())?;
    if let Some(prospective) = prospective {
        let bytes = prospective.as_bytes();
        if raw_digest(bytes) != pending.after_lock_digest {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        locks.push(ProvenLock {
            lock: LockFile::decode(bytes)?,
            preimage: false,
        });
    }
    let legacy_removal = legacy_removal_paths(pending, &locks)?;
    let mut selections = BTreeMap::<String, Vec<LockEntry>>::new();
    for proven in locks {
        for entry in proven.lock.packages.into_values() {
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
    authorized.extend(legacy_removal);
    if snapshot(lockfile_root)? != observed
        || (check_legacy && leaf(lockfile_root, LOCKFILE_NAMES[1])? != legacy)
    {
        return Err(StoreError::Changed);
    }
    guard.require_current_lock()?;
    Ok((selector, authorized))
}

/// Legacy lock bytes authorize names to remove, never installation or execution.
/// The engine still checks exact raw tree and receipt digests in the journal
/// under the independently bound target parents before moving any evidence.
fn legacy_removal_paths(pending: &Record, locks: &[ProvenLock]) -> Result<Vec<String>, StoreError> {
    let [package, receipts @ ..] = pending.targets.as_slice() else {
        return Ok(Vec::new());
    };
    if !pending.lock_changed
        || receipts.len() > 1
        || package.kind != TargetKind::Package
        || pending
            .targets
            .iter()
            .any(|target| target.before_digest.is_none() || target.after_digest.is_some())
    {
        return Ok(Vec::new());
    }

    for proven in locks.iter().filter(|proven| proven.preimage) {
        let Some(entry) = proven.lock.packages.values().find(|entry| {
            entry.integrity.is_none()
                && valid_package_name(&entry.name)
                && package.live_path == format!("packages/{}", package_filesystem_key(&entry.name))
        }) else {
            continue;
        };
        if let [receipt] = receipts
            && (receipt.kind != TargetKind::Receipt
                || receipt.live_path
                    != format!("packages/{}", admission_receipt_path(&entry.name)?))
        {
            return Ok(Vec::new());
        }
        if crate::install_plan::plan_remove(&proven.lock, &entry.name)
            .is_ok_and(|plan| raw_digest(&plan.lock_bytes) == pending.after_lock_digest)
        {
            return Ok(pending
                .targets
                .iter()
                .map(|target| target.live_path.clone())
                .collect());
        }
    }
    Ok(Vec::new())
}

struct ProvenLock {
    lock: LockFile,
    preimage: bool,
}

fn proven_locks(
    lockfile_root: &Root,
    selected: &LockSnapshot,
    pending: &Record,
    selector: LockSelector,
    legacy: Option<&LeafEvidence>,
) -> Result<Vec<ProvenLock>, StoreError> {
    let before = pending.before_lock_digest.as_deref();
    let after = pending.after_lock_digest.as_str();
    let mut proven = Vec::new();
    let live = match selector {
        LockSelector::Canonical => selected.canonical_bytes.as_deref(),
        LockSelector::Legacy
            if selected.selected_name == Some(LOCKFILE_NAMES[1]) && before == Some(after) =>
        {
            selected.selected_bytes.as_deref()
        }
        LockSelector::Legacy => return Err(StoreError::AmbiguousPackageTransaction),
    };
    if let Some(bytes) = live {
        let hash = raw_digest(bytes);
        if Some(hash.as_str()) != before && hash != after {
            return Err(StoreError::AmbiguousPackageTransaction);
        }
        proven.push(ProvenLock {
            lock: LockFile::decode(bytes)?,
            preimage: Some(hash.as_str()) == before,
        });
    } else if before.is_some() {
        return Err(StoreError::AmbiguousPackageTransaction);
    }
    if let Some(legacy) = legacy {
        // The source of a migration remains a separate pinned administrative
        // input. It is never confused with the absent canonical preimage.
        proven.push(ProvenLock {
            lock: LockFile::decode(&legacy.bytes)?,
            preimage: true,
        });
    }
    for (name, expected, preimage) in [
        (
            format!(".noko-lock-backup-{}.json", pending.transaction_id),
            before,
            true,
        ),
        (
            format!(".noko-lock-stage-{}.json", pending.transaction_id),
            Some(after),
            false,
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
        proven.push(ProvenLock {
            lock: LockFile::decode(&evidence.bytes)?,
            preimage,
        });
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
