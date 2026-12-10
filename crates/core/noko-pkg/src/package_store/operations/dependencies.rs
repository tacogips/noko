//! Installed dependencies which an upsert relies on without reacquiring them.

use super::{StoreError, physical_present};
use crate::{
    index::package_filesystem_key,
    install_plan::{Candidate, PlanError, requirements},
    integrity::inspect_pinned_package,
    lockfile::{LockEntry, LockFile},
    store_lock::StoreGuard,
};
use std::collections::{BTreeMap, BTreeSet};

/// Requirements of the candidates which no candidate supplies but the lock does.
fn relied_on<'a>(
    lock: &'a LockFile,
    candidates: &[Candidate<'_>],
) -> Result<Vec<(crate::install_plan::Requirement, &'a LockEntry)>, PlanError> {
    let incoming: BTreeSet<_> = candidates
        .iter()
        .filter_map(|candidate| {
            let manifests = candidate.inspection.manifests();
            manifests
                .workflow
                .as_ref()
                .map(|(_, workflow)| workflow.name.as_str())
                .or_else(|| manifests.plugin.as_ref().map(|plugin| plugin.id.as_str()))
        })
        .collect();
    let mut result = Vec::new();
    for candidate in candidates {
        for requirement in requirements(candidate.inspection)? {
            if incoming.contains(requirement.package_id.as_str()) {
                continue;
            }
            if let Some(entry) = lock.packages.get(&requirement.package_id) {
                result.push((requirement, entry));
            }
        }
    }
    Ok(result)
}

/// Whether the installed tree of a locked package is present and matches its pin.
fn tree_matches(guard: &StoreGuard, entry: &LockEntry) -> Result<bool, StoreError> {
    if !physical_present(guard, &entry.name)? {
        return Ok(false);
    }
    Ok(guard
        .root()
        .open_dir(&package_filesystem_key(&entry.name))
        .ok()
        .and_then(|tree| inspect_pinned_package(&tree).ok())
        .is_some_and(|found| {
            entry
                .trusted_digest()
                .is_ok_and(|digest| digest == found.digest())
        }))
}

/// Fail closed unless every installed dependency the candidates rely on still
/// matches the lock. The caller holds the store lock across its decision.
pub(super) fn require_installed_dependencies(
    guard: &StoreGuard,
    lock: &LockFile,
    candidates: &[Candidate<'_>],
) -> Result<(), StoreError> {
    for (requirement, entry) in relied_on(lock, candidates)? {
        if !tree_matches(guard, entry)? {
            return Err(StoreError::DependencyMismatch(requirement.package_id));
        }
    }
    Ok(())
}

/// Manifest registries of installed dependencies which a candidate pins by a
/// selector other than the locked identity. Only a tree that still matches its
/// lock pin is evidence.
pub(super) fn retained_registries(
    guard: &StoreGuard,
    lock: &LockFile,
    candidates: &[Candidate<'_>],
) -> Result<BTreeMap<String, String>, StoreError> {
    let mut result = BTreeMap::new();
    for (requirement, entry) in relied_on(lock, candidates)? {
        let name = requirement.package_id;
        if requirement.registry.is_none()
            || requirement.registry == entry.registry
            || !physical_present(guard, &name)?
        {
            continue;
        }
        let root = guard.root().open_dir(&package_filesystem_key(&name))?;
        let inspection = inspect_pinned_package(&root)?;
        if inspection.digest() != entry.trusted_digest()? {
            continue;
        }
        if let Some((_, workflow)) = &inspection.manifests().workflow
            && let Some(registry) = &workflow.registry
        {
            result.insert(name, registry.clone());
        }
    }
    Ok(result)
}
