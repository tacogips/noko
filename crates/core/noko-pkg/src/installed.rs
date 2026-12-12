//! Read-only installed package admission under the persistent store lock.
#[path = "installed_receipt.rs"]
mod installed_receipt;
pub use installed_receipt::{
    AdmissionReceiptPublication, admission_receipt_path, capture_admission_receipt,
};
use installed_receipt::{CapturedReceipt, read_receipt};
#[cfg(unix)]
pub(crate) use installed_receipt::{StoredReceipt, stored_receipts};

use crate::{
    index::package_filesystem_key,
    integrity::{IntegrityError, PackageInspection, inspect_pinned_package},
    lockfile::{LOCKFILE_NAMES, LockEntry, LockFile, LockfileError},
    manifest::{MANIFEST_LIMIT, PackageKind, valid_package_name},
    store_lock::{StoreGuard, StoreLockError},
};
use noko_fsafe::{FsafeError, Identity, Root, StatInfo};
use noko_registry::catalog::{
    CatalogError, CatalogPackage, CatalogScope, PackageReader, ParentPackages, PluginEntry,
    PluginScope, ResolveError,
};
use noko_registry::{IntegrityStatus, PackageKind as RegistryKind, PackageManifestView};
use std::{
    io::ErrorKind,
    path::{Path, PathBuf},
};

const JOURNAL: &str = ".pkg-txn.json";

#[derive(Debug, thiserror::Error)]
pub enum InstalledError {
    #[error("package store lock: {0}")]
    Lock(#[from] StoreLockError),
    #[error("package filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("package inspection: {0}")]
    Inspection(#[from] IntegrityError),
    #[error("package lockfile: {0}")]
    Lockfile(#[from] LockfileError),
    #[error("package manifest: {0}")]
    Manifest(#[from] crate::manifest::ManifestError),
    #[error("pending package transaction")]
    PendingPackageTransaction,
    #[error("missing or invalid installed package trust")]
    InvalidTrust,
    #[error("installed package digest mismatch or installation changed during verification")]
    DigestMismatch,
}

#[derive(Debug, PartialEq, Eq)]
struct CapturedLeaf {
    stat: StatInfo,
    change_time: (i64, i64),
    bytes: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
struct SelectedLock {
    root: Identity,
    leaf: &'static str,
    data: CapturedLeaf,
}

impl SelectedLock {
    fn entry(&self, name: &str) -> Result<Option<LockEntry>, InstalledError> {
        Ok(LockFile::decode(&self.data.bytes)?.packages.remove(name))
    }
}

struct Admission {
    guard: StoreGuard,
    selection: SelectedLock,
    key: String,
    entry: LockEntry,
    receipt: Option<CapturedReceipt>,
}

struct LivePackage {
    root: Root,
    location: PathBuf,
    inspection: PackageInspection,
    view: PackageManifestView,
}

/// An installed store and the directory containing its trusted lockfile.
#[derive(Debug, Clone)]
pub struct InstalledReader {
    packages_root: PathBuf,
    lockfile_root: PathBuf,
}

impl InstalledReader {
    #[must_use]
    pub fn new(packages_root: PathBuf, lockfile_root: PathBuf) -> Self {
        Self {
            packages_root,
            lockfile_root,
        }
    }

    /// Execute a read while the store is fenced and its trusted lock digest is held.
    pub fn with_shared_guard_and_lock_digest<T>(
        &self,
        f: impl FnOnce(&StoreGuard, Option<&str>) -> Result<T, InstalledError>,
    ) -> Result<T, InstalledError> {
        let guard = self.guard()?;
        let selection = self.selected_lock()?;
        let digest = if let Some(selection) = &selection {
            LockFile::decode(&selection.data.bytes)?;
            Some(crate::pkgtxn::digest(&selection.data.bytes))
        } else {
            None
        };
        self.require_store(&guard)?;
        if self.selected_lock()? != selection {
            return Err(InstalledError::DigestMismatch);
        }
        let result = f(&guard, digest.as_deref())?;
        self.require_store(&guard)?;
        if self.selected_lock()? != selection {
            return Err(InstalledError::DigestMismatch);
        }
        Ok(result)
    }

    fn guard(&self) -> Result<StoreGuard, InstalledError> {
        let guard = StoreGuard::shared(Root::open(&self.packages_root, true, None)?)?;
        self.require_store(&guard)?;
        Ok(guard)
    }

    fn require_store(&self, guard: &StoreGuard) -> Result<(), InstalledError> {
        if guard
            .root()
            .names_at("")?
            .iter()
            .any(|entry| entry == JOURNAL)
        {
            return Err(InstalledError::PendingPackageTransaction);
        }
        if Root::open(&self.packages_root, true, None)?.identity() != guard.root().identity() {
            return Err(InstalledError::DigestMismatch);
        }
        guard.require_current_lock()?;
        Ok(())
    }

    fn selected_lock(&self) -> Result<Option<SelectedLock>, InstalledError> {
        let Some(root) = open_if_present(&self.lockfile_root)? else {
            return Ok(None);
        };
        let names = root.names_at("")?;
        let Some(leaf) = LOCKFILE_NAMES
            .into_iter()
            .find(|name| names.iter().any(|found| found == name))
        else {
            return Ok(None);
        };
        let data = capture_leaf(&root, leaf, true)?;
        Ok(Some(SelectedLock {
            root: root.identity(),
            leaf,
            data,
        }))
    }

    fn open_admission(&self, name: &str) -> Result<Admission, InstalledError> {
        let key = installed_key(name)?;
        let guard = self.guard()?;
        let selection = self.selected_lock()?.ok_or(InstalledError::InvalidTrust)?;
        let entry = selection.entry(name)?.ok_or(InstalledError::InvalidTrust)?;
        self.admit(guard, selection, key, entry)
    }

    fn admit(
        &self,
        guard: StoreGuard,
        selection: SelectedLock,
        key: String,
        entry: LockEntry,
    ) -> Result<Admission, InstalledError> {
        let receipt = self.current_receipt(&guard, &selection, &entry)?;
        let admission = Admission {
            guard,
            selection,
            key,
            entry,
            receipt,
        };
        self.require_admission(&admission)?;
        Ok(admission)
    }

    fn current_receipt(
        &self,
        guard: &StoreGuard,
        selection: &SelectedLock,
        entry: &LockEntry,
    ) -> Result<Option<CapturedReceipt>, InstalledError> {
        let lockfile_root = Root::open(&self.lockfile_root, true, None)?;
        if lockfile_root.identity() != selection.root {
            return Err(InstalledError::DigestMismatch);
        }
        read_receipt(guard.root(), &lockfile_root, entry)
    }

    fn require_admission(&self, admission: &Admission) -> Result<(), InstalledError> {
        self.require_store(&admission.guard)?;
        if self.selected_lock()?.as_ref() != Some(&admission.selection)
            || self.current_receipt(&admission.guard, &admission.selection, &admission.entry)?
                != admission.receipt
        {
            return Err(InstalledError::DigestMismatch);
        }
        Ok(())
    }

    fn live(&self, admission: &Admission) -> Result<LivePackage, InstalledError> {
        let entry = &admission.entry;
        let expected = entry.trusted_digest()?;
        let version = entry
            .version
            .as_deref()
            .ok_or(InstalledError::InvalidTrust)?;
        let root = admission.guard.root().open_dir(&admission.key)?;
        let location = root.stable_path()?;
        let inspection = inspect_pinned_package(&root)?;
        let mut view = inspection.registry_view(Some(expected))?;
        let kind_matches = matches!(
            (entry.kind, view.kind),
            (
                PackageKind::Workflow,
                RegistryKind::Workflow | RegistryKind::Combined
            ) | (PackageKind::Plugin, RegistryKind::Plugin)
        );
        if view.name != entry.name || view.version != version || !kind_matches {
            view.integrity = IntegrityStatus::Mismatch;
            view.name.clone_from(&entry.name);
            view.version = version.into();
        }
        if let Some(receipt) = &admission.receipt
            && (receipt.record.installation.as_os_str() != location.as_os_str()
                || receipt.record.view(IntegrityStatus::Verified)? != view)
        {
            return Err(InstalledError::DigestMismatch);
        }
        let live = LivePackage {
            root,
            location,
            inspection,
            view,
        };
        self.require_binding(admission, &live)?;
        Ok(live)
    }

    fn require_binding(
        &self,
        admission: &Admission,
        live: &LivePackage,
    ) -> Result<(), InstalledError> {
        self.require_admission(admission)?;
        if admission.guard.root().open_dir(&admission.key)?.identity() != live.root.identity()
            || live.root.stable_path()? != live.location
        {
            return Err(InstalledError::DigestMismatch);
        }
        Ok(())
    }

    fn revalidate(&self, admission: &Admission, live: &LivePackage) -> Result<(), InstalledError> {
        self.require_binding(admission, live)?;
        let again = inspect_pinned_package(&live.root)?;
        if again.digest() != live.inspection.digest()
            || again.declared_checksum_matches() != live.inspection.declared_checksum_matches()
            || again.action_payloads_covered() != live.inspection.action_payloads_covered()
        {
            return Err(InstalledError::DigestMismatch);
        }
        self.require_binding(admission, live)
    }

    /// Materialize a rank-preserving installed catalog candidate.
    pub fn inspect(
        &self,
        name: &str,
        scope: CatalogScope,
    ) -> Result<CatalogPackage, InstalledError> {
        let admission = self.open_admission(name)?;
        match self.live(&admission) {
            Ok(live) => Ok(CatalogPackage {
                scope,
                root: live.location,
                manifest: live.view,
            }),
            Err(error) => {
                self.require_admission(&admission)?;
                let receipt = admission.receipt.as_ref().ok_or(error)?;
                Ok(CatalogPackage {
                    scope,
                    root: receipt.record.installation.clone(),
                    manifest: receipt.record.view(IntegrityStatus::Mismatch)?,
                })
            }
        }
    }

    /// Build a plugin candidate from the installed tree or its trusted receipt.
    pub fn inspect_plugin(
        &self,
        name: &str,
        scope: PluginScope,
        enabled: bool,
    ) -> Result<PluginEntry, InstalledError> {
        let admission = self.open_admission(name)?;
        let actual = self.live_plugin(&admission, scope, enabled);
        let Some(receipt) = &admission.receipt else {
            return actual;
        };
        self.require_admission(&admission)?;
        let fallback = receipt.record.plugin(scope, enabled)?;
        match actual {
            Ok(actual)
                if actual.integrity == IntegrityStatus::Verified
                    && actual.id == fallback.id
                    && actual.manifest_digest == fallback.manifest_digest
                    && actual.actions == fallback.actions =>
            {
                Ok(actual)
            }
            _ => Ok(fallback),
        }
    }

    fn live_plugin(
        &self,
        admission: &Admission,
        scope: PluginScope,
        enabled: bool,
    ) -> Result<PluginEntry, InstalledError> {
        let live = self.live(admission)?;
        let plugin = live
            .inspection
            .manifests()
            .plugin
            .as_ref()
            .ok_or(InstalledError::InvalidTrust)?;
        let bytes = capture_leaf(&live.root, "noko-plugin.toml", false)?;
        let raw = std::str::from_utf8(&bytes.bytes).map_err(|_| InstalledError::InvalidTrust)?;
        if &crate::plugin_manifest::PluginManifest::decode(raw)
            .map_err(|_| InstalledError::InvalidTrust)?
            != plugin
        {
            return Err(InstalledError::DigestMismatch);
        }
        self.revalidate(admission, &live)?;
        require_leaf(&live.root, "noko-plugin.toml", false, &bytes)?;
        self.require_binding(admission, &live)?;
        let id = if live.view.integrity == IntegrityStatus::Mismatch
            && admission.entry.kind == PackageKind::Plugin
        {
            admission.entry.name.clone()
        } else {
            plugin.id.clone()
        };
        Ok(PluginEntry {
            id,
            scope,
            enabled,
            integrity: live.view.integrity,
            manifest_digest: ring::digest::digest(&ring::digest::SHA256, &bytes.bytes)
                .as_ref()
                .try_into()
                .expect("SHA-256 produces 32 bytes"),
            actions: live.view.plugin_actions,
        })
    }

    /// Visit a verified package under the installed lock. Only proven absence
    /// of both the lock entry and its physical package returns None.
    pub fn with_plugin_package<T, E>(
        &self,
        name: &str,
        visit: impl FnOnce(&Root, &LockEntry, &PackageInspection) -> Result<T, E>,
    ) -> Result<Option<T>, E>
    where
        E: From<InstalledError>,
    {
        let key = installed_key(name)?;
        let guard = match self.guard() {
            Ok(guard) => guard,
            Err(InstalledError::Filesystem(error)) if missing(&error) => {
                let selection = self.selected_lock()?;
                if selected_entry(selection.as_ref(), name)?.is_none()
                    && open_if_present(&self.packages_root)?.is_none()
                    && self.selected_lock()? == selection
                {
                    return Ok(None);
                }
                return Err(InstalledError::InvalidTrust.into());
            }
            Err(error) => return Err(error.into()),
        };
        let selection = self.selected_lock()?;
        let entry = selected_entry(selection.as_ref(), name)?;
        match (selection, entry) {
            (Some(selection), Some(entry)) => {
                let admission = self.admit(guard, selection, key, entry)?;
                let live = match self.live(&admission) {
                    Ok(live) if live.view.integrity == IntegrityStatus::Verified => live,
                    Ok(_) => return Err(InstalledError::DigestMismatch.into()),
                    Err(_) if admission.receipt.is_some() => {
                        return Err(InstalledError::DigestMismatch.into());
                    }
                    Err(error) => return Err(error.into()),
                };
                let generation = tree_generation(&live.root)?;
                let result = visit(&live.root, &admission.entry, &live.inspection);
                self.revalidate(&admission, &live)?;
                if tree_generation(&live.root)? != generation {
                    return Err(InstalledError::DigestMismatch.into());
                }
                self.require_binding(&admission, &live)?;
                result.map(Some)
            }
            (selection, None) => {
                if !entry_absent(guard.root(), &key)? || self.selected_lock()? != selection {
                    return Err(InstalledError::InvalidTrust.into());
                }
                self.require_store(&guard)?;
                if !entry_absent(guard.root(), &key)? {
                    return Err(InstalledError::InvalidTrust.into());
                }
                Ok(None)
            }
            (None, Some(_)) => Err(InstalledError::InvalidTrust.into()),
        }
    }

    fn verify_workflow(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
    ) -> Result<(Admission, LivePackage, Root, String), CatalogError> {
        if package.manifest.integrity != IntegrityStatus::Verified {
            return Err(digest_mismatch());
        }
        let admission = self
            .open_admission(&package.manifest.name)
            .map_err(map_admission_error)?;
        let live = self.live(&admission).map_err(map_admission_error)?;
        if live.view != package.manifest || live.location != package.root {
            return Err(digest_mismatch());
        }
        let relative = live
            .view
            .workflows
            .iter()
            .find(|entry| entry.id == workflow_id)
            .and_then(|entry| entry.path.to_str())
            .ok_or(CatalogError::InvalidSource)?
            .to_owned();
        let workflow = live
            .root
            .open_dir(&relative)
            .map_err(|_| digest_mismatch())?;
        Ok((admission, live, workflow, relative))
    }

    fn require_workflow(
        &self,
        live: &LivePackage,
        workflow: &Root,
        relative: &str,
    ) -> Result<(), CatalogError> {
        if live
            .root
            .open_dir(relative)
            .map_err(|_| digest_mismatch())?
            .identity()
            != workflow.identity()
            || workflow.stable_path().map_err(|_| digest_mismatch())?
                != live.location.join(relative)
        {
            return Err(digest_mismatch());
        }
        Ok(())
    }
}

/// Verify an installed package and its detached receipt under the caller's
/// already-held write guard. The caller supplies the pinned lock root and
/// the exact lock entry from its checked snapshot without reacquiring Shared.
pub(crate) fn verify_live_admission_receipt(
    guard: &StoreGuard,
    lockfile_root: &Root,
    entry: &LockEntry,
) -> Result<Option<Root>, InstalledError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let Some(receipt) = read_receipt(guard.root(), lockfile_root, entry)? else {
        return Ok(None);
    };
    let key = installed_key(&entry.name)?;
    if !guard.root().names_at("")?.iter().any(|name| name == &key) {
        return Ok(None);
    }
    let root = guard.root().open_dir(&key)?;
    let inspection = inspect_pinned_package(&root)?;
    if root.stable_path()?.as_os_str() != receipt.record.installation.as_os_str()
        || receipt.record.view(IntegrityStatus::Verified)?
            != inspection.registry_view(Some(entry.trusted_digest()?))?
    {
        return Ok(None);
    }
    if inspection.manifests().plugin.is_some() {
        let plugin = capture_leaf(&root, "noko-plugin.toml", false)?;
        let recorded = receipt.record.plugin(PluginScope::Project, true)?;
        let actual = ring::digest::digest(&ring::digest::SHA256, &plugin.bytes);
        if actual.as_ref() != recorded.manifest_digest {
            return Ok(None);
        }
        require_leaf(&root, "noko-plugin.toml", false, &plugin)?;
    }
    if read_receipt(guard.root(), lockfile_root, entry)?.as_ref() != Some(&receipt)
        || !guard.root().names_at("")?.iter().any(|name| name == &key)
        || guard.root().open_dir(&key)?.identity() != root.identity()
        || root.stable_path()?.as_os_str() != receipt.record.installation.as_os_str()
    {
        return Err(InstalledError::DigestMismatch);
    }
    guard.require_current_lock()?;
    Ok(Some(root))
}

fn selected_entry(
    selection: Option<&SelectedLock>,
    name: &str,
) -> Result<Option<LockEntry>, InstalledError> {
    selection
        .map(|selected| selected.entry(name))
        .transpose()
        .map(Option::flatten)
}

fn installed_key(name: &str) -> Result<String, InstalledError> {
    if !valid_package_name(name) {
        return Err(InstalledError::InvalidTrust);
    }
    Ok(package_filesystem_key(name))
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == ErrorKind::NotFound)
}

fn open_if_present(path: &Path) -> Result<Option<Root>, InstalledError> {
    match Root::open(path, true, None) {
        Ok(root) => Ok(Some(root)),
        Err(error) if missing(&error) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn entry_absent(root: &Root, key: &str) -> Result<bool, InstalledError> {
    match root.stat_at(key) {
        Ok(_) => Ok(false),
        Err(error) if missing(&error) => Ok(true),
        Err(error) => Err(error.into()),
    }
}

#[cfg(unix)]
fn capture_leaf(root: &Root, name: &str, private: bool) -> Result<CapturedLeaf, InstalledError> {
    use std::{io::Read, os::unix::fs::MetadataExt};

    let stat = root.stat_at(name)?;
    if stat.info.size > MANIFEST_LIMIT
        || (private && (stat.info.nlink != 1 || stat.info.mode & 0o022 != 0))
    {
        return Err(InstalledError::InvalidTrust);
    }
    let mut file = crate::checked_file::CheckedFile::open(root, name, stat)?;
    let io = |op, source| FsafeError::Io {
        op,
        path: name.into(),
        source,
    };
    let meta = file
        .file
        .metadata()
        .map_err(|err| io("inspect installed metadata", err))?;
    let change_time = (meta.ctime(), meta.ctime_nsec());
    let mut bytes = vec![0; stat.info.size as usize];
    file.file
        .read_exact(&mut bytes)
        .map_err(|err| io("read installed metadata", err))?;
    file.verify(root, name)?;
    Ok(CapturedLeaf {
        stat,
        change_time,
        bytes,
    })
}

#[cfg(not(unix))]
fn capture_leaf(_root: &Root, _name: &str, _private: bool) -> Result<CapturedLeaf, InstalledError> {
    Err(InstalledError::InvalidTrust)
}

fn require_leaf(
    root: &Root,
    name: &str,
    private: bool,
    previous: &CapturedLeaf,
) -> Result<(), InstalledError> {
    if &capture_leaf(root, name, private)? != previous {
        return Err(InstalledError::DigestMismatch);
    }
    Ok(())
}

// Rehash content after opaque callbacks and also check change generations:
// a file modified during the visit and restored before hashing must reject.
#[cfg(unix)]
fn tree_generation(root: &Root) -> Result<[u8; 32], InstalledError> {
    use noko_fsafe::FileKind;
    use std::os::unix::fs::MetadataExt;

    fn record(
        path: &Path,
        relative: &str,
        stat: StatInfo,
        hash: &mut ring::digest::Context,
    ) -> Result<(), InstalledError> {
        let metadata = std::fs::symlink_metadata(path).map_err(|source| FsafeError::Io {
            op: "inspect installed entry generation",
            path: path.display().to_string(),
            source,
        })?;
        let kind_matches = (metadata.is_file() && stat.info.kind == FileKind::Regular)
            || (metadata.is_dir() && stat.info.kind == FileKind::Directory);
        if !kind_matches
            || metadata.dev() != stat.info.identity.dev
            || metadata.ino() != stat.info.identity.ino
            || metadata.mode() != stat.info.mode
            || metadata.len() != stat.info.size
            || metadata.nlink() != stat.info.nlink
            || metadata.uid() != stat.info.uid
            || i128::from(metadata.mtime()) * 1_000_000_000 + i128::from(metadata.mtime_nsec())
                != stat.mtime_ns
        {
            return Err(InstalledError::DigestMismatch);
        }
        hash.update(&(relative.len() as u64).to_be_bytes());
        hash.update(relative.as_bytes());
        hash.update(&stat.info.identity.dev.to_be_bytes());
        hash.update(&stat.info.identity.ino.to_be_bytes());
        hash.update(&stat.info.mode.to_be_bytes());
        hash.update(&stat.info.uid.to_be_bytes());
        hash.update(&stat.info.nlink.to_be_bytes());
        hash.update(&stat.info.size.to_be_bytes());
        hash.update(&stat.mtime_ns.to_be_bytes());
        hash.update(&metadata.ctime().to_be_bytes());
        hash.update(&metadata.ctime_nsec().to_be_bytes());
        Ok(())
    }

    fn walk(
        root: &Root,
        prefix: &str,
        depth: usize,
        count: &mut usize,
        hash: &mut ring::digest::Context,
    ) -> Result<(), InstalledError> {
        if depth > 128 {
            return Err(InstalledError::DigestMismatch);
        }
        let parent = root.stable_path()?;
        for leaf in root.names_at("")? {
            *count += 1;
            let relative = if prefix.is_empty() {
                leaf.clone()
            } else {
                format!("{prefix}/{leaf}")
            };
            if *count > crate::archive::MAX_ENTRIES || relative.len() > 4096 {
                return Err(InstalledError::DigestMismatch);
            }
            let stat = root.stat_at(&leaf)?;
            record(&parent.join(&leaf), &relative, stat, hash)?;
            if stat.info.kind == FileKind::Directory {
                let child = root.open_dir(&leaf)?;
                if child.identity() != stat.info.identity {
                    return Err(InstalledError::DigestMismatch);
                }
                walk(&child, &relative, depth + 1, count, hash)?;
            }
            if root.stat_at(&leaf)? != stat {
                return Err(InstalledError::DigestMismatch);
            }
        }
        Ok(())
    }

    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let path = root.stable_path()?;
    let stat = root.stat_at("")?;
    record(&path, "", stat, &mut hash)?;
    walk(root, "", 0, &mut 0, &mut hash)?;
    if root.stable_path()? != path || root.stat_at("")? != stat {
        return Err(InstalledError::DigestMismatch);
    }
    Ok(hash
        .finish()
        .as_ref()
        .try_into()
        .expect("SHA-256 produces 32 bytes"))
}

#[cfg(not(unix))]
fn tree_generation(_root: &Root) -> Result<[u8; 32], InstalledError> {
    Err(InstalledError::InvalidTrust)
}

fn digest_mismatch() -> CatalogError {
    CatalogError::Resolve(ResolveError::DigestMismatch)
}

fn map_admission_error(error: InstalledError) -> CatalogError {
    match error {
        InstalledError::DigestMismatch
        | InstalledError::InvalidTrust
        | InstalledError::Inspection(_) => digest_mismatch(),
        InstalledError::Filesystem(ref error) if missing(error) => digest_mismatch(),
        _ => CatalogError::InvalidSource,
    }
}

impl PackageReader for InstalledReader {
    fn read_verified(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
    ) -> Result<Vec<u8>, CatalogError> {
        let (admission, live, workflow, relative) = self.verify_workflow(package, workflow_id)?;
        let captured =
            capture_leaf(&workflow, "workflow.json", false).map_err(|_| digest_mismatch())?;
        self.revalidate(&admission, &live)
            .map_err(map_admission_error)?;
        self.require_workflow(&live, &workflow, &relative)?;
        require_leaf(&workflow, "workflow.json", false, &captured)
            .map_err(|_| digest_mismatch())?;
        self.require_binding(&admission, &live)
            .map_err(map_admission_error)?;
        Ok(captured.bytes)
    }

    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        let (admission, live, workflow, relative) = self.verify_workflow(package, workflow_id)?;
        let captured =
            capture_leaf(&workflow, "workflow.json", false).map_err(|_| digest_mismatch())?;
        let generation = tree_generation(&live.root).map_err(|_| digest_mismatch())?;
        let result = visit(&live.root);
        self.revalidate(&admission, &live)
            .map_err(map_admission_error)?;
        if tree_generation(&live.root).map_err(|_| digest_mismatch())? != generation {
            return Err(digest_mismatch());
        }
        self.require_workflow(&live, &workflow, &relative)?;
        require_leaf(&workflow, "workflow.json", false, &captured)
            .map_err(|_| digest_mismatch())?;
        self.require_binding(&admission, &live)
            .map_err(map_admission_error)?;
        result
    }

    fn canonical_workflow_locator(
        &self,
        package: &CatalogPackage,
        workflow: &noko_registry::WorkflowEntry,
    ) -> Result<Option<PathBuf>, CatalogError> {
        let admission = self
            .open_admission(&package.manifest.name)
            .map_err(map_admission_error)?;
        let Some(receipt) = &admission.receipt else {
            return Ok(None);
        };
        let authority = receipt
            .record
            .view(package.manifest.integrity)
            .map_err(map_admission_error)?;
        if package.root.as_os_str() != receipt.record.installation.as_os_str()
            || authority != package.manifest
            || !authority.workflows.contains(workflow)
        {
            return Ok(None);
        }
        self.require_admission(&admission)
            .map_err(map_admission_error)?;
        if workflow.path.as_os_str().is_empty() {
            Ok(Some(receipt.record.installation.clone()))
        } else {
            Ok(Some(receipt.record.installation.join(&workflow.path)))
        }
    }
}

impl ParentPackages for InstalledReader {
    /// The trusted lockfile's workflow packages that this user store can
    /// inspect. A missing store or lockfile supplies nothing.
    fn installed(&self) -> Vec<CatalogPackage> {
        let Ok(Some(selection)) = self.selected_lock() else {
            return Vec::new();
        };
        let Ok(lock) = LockFile::decode(&selection.data.bytes) else {
            return Vec::new();
        };
        lock.packages
            .values()
            .filter(|entry| entry.kind == PackageKind::Workflow)
            .filter_map(|entry| self.inspect(&entry.name, CatalogScope::User).ok())
            .collect()
    }
}
