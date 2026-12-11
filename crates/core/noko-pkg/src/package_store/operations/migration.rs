//! One-time adoption of lock entries recorded outside the configured lock root.
//!
//! Earlier builds wrote the user-scope lockfile into whichever working directory
//! an operation ran from. A lockfile found in a directory proves nothing by
//! itself, so the only evidence is the store's own private admission receipts:
//! each names the lock root it was issued for and fingerprints its exact entry.

use super::{PackageStore, StoreError, missing, persistent_lock_is_missing, require_before};
use crate::{
    index::package_filesystem_key,
    installed::{StoredReceipt, admission_receipt_path, stored_receipts},
    integrity::inspect_pinned_package,
    lockfile::{LOCKFILE_NAMES, LockEntry, LockFile},
    materialize::relative_reference,
};
use noko_fsafe::{Root, SyncMode};
use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
};

/// A lock entry copied into the configured lockfile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MigratedEntry {
    pub name: String,
    /// The original lockfile, which is left unchanged.
    pub source: PathBuf,
}

/// A stale admission receipt whose lock entry could not be trusted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkippedEntry {
    pub name: String,
    /// The directory the receipt says held the original lockfile.
    pub source_root: PathBuf,
    pub reason: String,
}

/// What [`PackageStore::migrate_lockfile`] did. Empty when nothing was stale.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LockMigration {
    /// The lockfile which received the copied entries.
    pub destination: PathBuf,
    pub copied: Vec<MigratedEntry>,
    pub skipped: Vec<SkippedEntry>,
}

struct Adoption {
    receipt: StoredReceipt,
    entry: LockEntry,
    source: PathBuf,
}

#[derive(Default)]
struct Assessment {
    adoptions: BTreeMap<String, Adoption>,
    skipped: Vec<SkippedEntry>,
}

impl PackageStore<'_> {
    /// Copy lock entries which the store's receipts bind to another lock root
    /// into the configured lockfile, then rebind those receipts.
    ///
    /// Entries already in the configured lockfile always win. The original
    /// lockfiles are never modified. An interrupted run is completed by the
    /// next one. Nothing is written when there is nothing to adopt.
    pub fn migrate_lockfile(&self) -> Result<LockMigration, StoreError> {
        match self.config.open() {
            Ok((_, packages, _)) => {
                if persistent_lock_is_missing(&packages)? {
                    return Ok(LockMigration::default());
                }
            }
            Err(StoreError::Filesystem(error)) if missing(&error) => {
                return Ok(LockMigration::default());
            }
            Err(error) => return Err(error),
        }
        let preview = self.read(false, |_, lockfile, guard, before| {
            assess(guard.root(), lockfile, &before.decoded_or_default()?)
        })?;
        if preview.adoptions.is_empty() && preview.skipped.is_empty() {
            return Ok(LockMigration::default());
        }
        let destination = self.config.lockfile_root().join(LOCKFILE_NAMES[0]);
        if preview.adoptions.is_empty() {
            return Ok(LockMigration {
                destination,
                copied: Vec::new(),
                skipped: preview.skipped,
            });
        }

        let mutation = self.begin(false)?;
        let anchor = mutation.before.decoded_or_default()?;
        let Assessment { adoptions, skipped } =
            assess(mutation.guard.root(), &mutation.lockfile, &anchor)?;
        let mut merged = anchor.clone();
        for (name, adoption) in &adoptions {
            merged
                .packages
                .entry(name.clone())
                .or_insert_with(|| adoption.entry.clone());
        }
        // An empty upsert checks the whole graph and produces canonical bytes.
        let plan = crate::install_plan::plan_upsert(&merged, &[])?;
        require_before(&self.config, &mutation)?;
        if merged != anchor {
            mutation
                .lockfile
                .write_atomic(LOCKFILE_NAMES[0], &plan.lock_bytes, 0o600)?;
            mutation.lockfile.sync_dir(SyncMode::FullBarrier)?;
        }
        let written = LockFile::decode(&plan.lock_bytes)?;
        let mut copied = Vec::new();
        for (name, adoption) in adoptions {
            let entry = written.packages.get(&name).ok_or(StoreError::InvalidLock)?;
            let bytes =
                adoption
                    .receipt
                    .rebound(mutation.guard.root(), &mutation.lockfile, entry)?;
            mutation
                .guard
                .root()
                .write_atomic(&admission_receipt_path(&name)?, &bytes, 0o600)?;
            copied.push(MigratedEntry {
                name,
                source: adoption.source,
            });
        }
        Ok(LockMigration {
            destination,
            copied,
            skipped,
        })
    }
}

fn assess(packages: &Root, lockfile: &Root, anchor: &LockFile) -> Result<Assessment, StoreError> {
    let anchor_root = lockfile.stable_path()?;
    let mut result = Assessment::default();
    for receipt in stored_receipts(packages)? {
        if receipt.lock_root() == anchor_root {
            continue;
        }
        let name = receipt.name().to_owned();
        let source_root = receipt.lock_root().to_owned();
        match adoption(packages, lockfile, anchor, receipt) {
            Ok(adoption) => {
                result.adoptions.insert(name, adoption);
            }
            Err(reason) => result.skipped.push(SkippedEntry {
                name,
                source_root,
                reason,
            }),
        }
    }
    // Never publish an entry whose dependencies would be absent.
    loop {
        let unresolved = result.adoptions.iter().find_map(|(name, adoption)| {
            adoption
                .entry
                .dependencies
                .iter()
                .find(|dependency| {
                    !anchor.packages.contains_key(*dependency)
                        && !result.adoptions.contains_key(*dependency)
                })
                .map(|dependency| (name.clone(), dependency.clone()))
        });
        let Some((name, dependency)) = unresolved else {
            return Ok(result);
        };
        if let Some(adoption) = result.adoptions.remove(&name) {
            result.skipped.push(SkippedEntry {
                name,
                source_root: adoption.receipt.lock_root().to_owned(),
                reason: format!("its dependency {dependency} is not available"),
            });
        }
    }
}

/// Decide whether one stale receipt proves a lock entry, or say why not.
fn adoption(
    packages: &Root,
    lockfile: &Root,
    anchor: &LockFile,
    receipt: StoredReceipt,
) -> Result<Adoption, String> {
    let text = |error: &dyn std::fmt::Display| error.to_string();
    if packages.stable_path().map_err(|e| text(&e))? != receipt.store_root() {
        return Err("its admission receipt belongs to another package store".into());
    }
    let root = Root::open(receipt.lock_root(), true, None)
        .map_err(|error| format!("the original lockfile directory cannot be opened: {error}"))?;
    let snapshot = super::super::snapshot(&root)
        .map_err(|error| format!("the original lockfile cannot be read safely: {error}"))?;
    let Some(selected) = snapshot.selected_name else {
        return Err("the original lockfile no longer exists".into());
    };
    let original = snapshot
        .decoded_or_default()
        .map_err(|error| format!("the original lockfile is invalid: {error}"))?;
    let entry = original
        .packages
        .get(receipt.name())
        .ok_or("the original lockfile no longer lists it")?;
    if !receipt.binds(entry).map_err(|e| text(&e))? {
        return Err("the original lockfile entry does not match its admission receipt".into());
    }
    let digest = entry.trusted_digest().map_err(|e| text(&e))?;
    let installed = packages
        .open_dir(&package_filesystem_key(receipt.name()))
        .ok()
        .and_then(|tree| inspect_pinned_package(&tree).ok());
    if digest != receipt.package_digest() || installed.is_none_or(|tree| tree.digest() != digest) {
        return Err("the installed tree is missing or does not match the lock".into());
    }
    let from = root.stable_path().map_err(|e| text(&e))?;
    let to = lockfile.stable_path().map_err(|e| text(&e))?;
    let entry = rebased(entry, &from, &to)?;
    if let Some(existing) = anchor.packages.get(receipt.name())
        && normalized(existing) != normalized(&entry)
    {
        return Err("the user lockfile already has a different entry".into());
    }
    receipt
        .rebound(packages, lockfile, &entry)
        .map_err(|error| format!("its admission receipt does not match the entry: {error}"))?;
    Ok(Adoption {
        source: from.join(selected),
        receipt,
        entry,
    })
}

fn normalized(entry: &LockEntry) -> LockEntry {
    let mut entry = entry.clone();
    entry.dependencies.sort();
    entry.plugins.sort();
    entry
}

/// Keep a local reference pointing at the same place from another lock root.
fn rebased(entry: &LockEntry, from: &Path, to: &Path) -> Result<LockEntry, String> {
    let mut entry = entry.clone();
    let Some(reference) = entry.source.reference.as_deref() else {
        return Ok(entry);
    };
    if Path::new(reference).is_absolute()
        || !matches!(entry.source.kind.as_str(), "Source" | "Archive")
    {
        return Ok(entry);
    }
    // The reference was computed between canonical paths: resolve it lexically.
    let mut target = from.to_owned();
    for component in Path::new(reference).components() {
        match component {
            Component::ParentDir => {
                target.pop();
            }
            Component::CurDir => {}
            other => target.push(other),
        }
    }
    // Locked archive replay compares an absolute archive path exactly.
    let moved = if entry.source.kind == "Source" {
        relative_reference(to, &target)
    } else {
        target
    };
    entry.source.reference = Some(
        moved
            .to_str()
            .ok_or("its source path is not valid UTF-8")?
            .to_owned(),
    );
    Ok(entry)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lockfile::LockSource;

    #[test]
    fn local_references_are_rebased_to_the_same_target() {
        let entry = |kind: &str, reference: &str| LockEntry {
            name: "fixture".into(),
            version: Some("1.0.0".into()),
            kind: crate::manifest::PackageKind::Workflow,
            registry: None,
            branch: None,
            integrity: None,
            checksum: None,
            checksum_algorithm: None,
            source: LockSource {
                kind: kind.into(),
                reference: Some(reference.into()),
                git_revision: None,
                archive_digest_algorithm: None,
                archive_digest: None,
            },
            dependencies: Vec::new(),
            plugins: Vec::new(),
        };
        let moved = |kind: &str, reference: &str| {
            rebased(
                &entry(kind, reference),
                Path::new("/base/old/project"),
                Path::new("/base/home/.noko"),
            )
            .unwrap()
            .source
            .reference
            .unwrap()
        };
        assert_eq!(moved("Source", "../sources/x"), "../../old/sources/x");
        assert_eq!(moved("Source", "."), "../../old/project");
        assert_eq!(moved("Source", "/elsewhere/x"), "/elsewhere/x");
        assert_eq!(moved("Archive", "../x.nokopkg"), "/base/old/x.nokopkg");
        assert_eq!(moved("Registry", "packages/x"), "packages/x");
    }
}
