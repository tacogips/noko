//! Transaction-produced provenance outside the portable lockfile and installed tree.

use super::{CapturedLeaf, InstalledError, capture_leaf, installed_key, missing, require_leaf};
use crate::{
    integrity::inspect_pinned_package,
    lockfile::LockEntry,
    manifest::{MANIFEST_LIMIT, PackageKind},
    plugin_manifest::PluginManifest,
    store_lock::StoreGuard,
};
use noko_fsafe::{FileKind, Root, StatInfo};
use noko_registry::{
    IntegrityStatus, PackageKind as RegistryKind, PackageManifestView, WorkflowEntry,
    catalog::{PluginEntry, PluginScope},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    path::{Component, Path, PathBuf},
};

const DIRECTORY: &str = ".pkg-admissions";
const SCHEMA_VERSION: u8 = 1;

#[derive(Debug)]
pub struct AdmissionReceiptPublication {
    /// Path under the configured packages root, for the transaction target.
    pub store_relative_path: String,
    /// Canonical bytes to place in an owner-private staged receipt file.
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct InstalledReceipt {
    store_root: PathBuf,
    lock_root: PathBuf,
    pub(super) installation: PathBuf,
    name: String,
    version: String,
    kind: Shape,
    package_digest: String,
    lock_entry_digest: [u8; 32],
    workflows: Vec<WorkflowReceipt>,
    plugin: Option<PluginReceipt>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Shape {
    Workflow,
    Plugin,
    Combined,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WorkflowReceipt {
    id: String,
    relative_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PluginReceipt {
    manifest: PluginManifest,
    manifest_digest: [u8; 32],
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Envelope {
    schema_version: u8,
    digest: [u8; 32],
    record: InstalledReceipt,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) struct CapturedReceipt {
    pub(super) record: InstalledReceipt,
    directory: noko_fsafe::Identity,
    file: CapturedLeaf,
}

pub fn admission_receipt_path(name: &str) -> Result<String, InstalledError> {
    Ok(format!("{DIRECTORY}/{}.json", installed_key(name)?))
}

/// Capture durable locator and rank metadata from a verified private stage.
/// The exclusive guard must pin the configured package store. This function
/// only returns journal input and never creates the receipt directory or
/// publishes anything. The transaction owns private directory bootstrap and
/// keeps package, receipt and lockfile replacement under the same commit.
pub fn capture_admission_receipt(
    guard: &StoreGuard,
    lockfile_root: &Root,
    staged_package: &Root,
    entry: &LockEntry,
) -> Result<AdmissionReceiptPublication, InstalledError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let key = installed_key(&entry.name)?;
    let package_store = guard.root().stable_path()?;
    let lock_root = lockfile_root.stable_path()?;
    let stage_path = staged_package.stable_path()?;
    let stage_parent = stage_path.parent().ok_or(InstalledError::InvalidTrust)?;
    let stage_name = stage_parent
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(InstalledError::InvalidTrust)?;
    let stage_id = stage_name
        .strip_prefix(".noko-pkg-stage-")
        .ok_or(InstalledError::InvalidTrust)?;
    let id = uuid::Uuid::parse_str(stage_id).map_err(|_| InstalledError::InvalidTrust)?;
    if id.to_string() != stage_id
        || stage_parent.parent() != Some(package_store.as_path())
        || stage_path.file_name().and_then(|name| name.to_str()) != Some(key.as_str())
    {
        return Err(InstalledError::InvalidTrust);
    }
    let pin_stage = || {
        let stage = guard.root().open_dir(stage_name)?;
        require_private(stage.stat_at("")?, FileKind::Directory)?;
        if stage.open_dir(&key)?.identity() != staged_package.identity()
            || stage.stable_path()? != stage_parent
            || staged_package.stable_path()? != stage_path
        {
            return Err(InstalledError::DigestMismatch);
        }
        Ok::<_, InstalledError>(())
    };
    pin_stage()?;
    let inspection = inspect_pinned_package(staged_package)?;
    let view = inspection.registry_view(Some(entry.trusted_digest()?))?;
    if view.integrity != IntegrityStatus::Verified {
        return Err(InstalledError::DigestMismatch);
    }

    let mut workflows = Vec::with_capacity(view.workflows.len());
    for workflow in view.workflows {
        let expected = workflow.path.to_str().ok_or(InstalledError::InvalidTrust)?;
        let directory = staged_package.open_dir(expected)?;
        let observed = directory.stable_path()?;
        let relative = observed
            .strip_prefix(&stage_path)
            .ok()
            .and_then(Path::to_str)
            .ok_or(InstalledError::InvalidTrust)?;
        if relative != expected
            || staged_package.open_dir(relative)?.identity() != directory.identity()
        {
            return Err(InstalledError::DigestMismatch);
        }
        workflows.push(WorkflowReceipt {
            id: workflow.id,
            relative_path: relative.into(),
        });
    }
    let raw_plugin = if let Some(manifest) = &inspection.manifests().plugin {
        let raw = capture_leaf(staged_package, "noko-plugin.toml", false)?;
        let input = std::str::from_utf8(&raw.bytes).map_err(|_| InstalledError::InvalidTrust)?;
        if &PluginManifest::decode(input).map_err(|_| InstalledError::InvalidTrust)? != manifest {
            return Err(InstalledError::DigestMismatch);
        }
        Some(raw)
    } else {
        None
    };
    let plugin = inspection
        .manifests()
        .plugin
        .as_ref()
        .zip(raw_plugin.as_ref())
        .map(|(manifest, raw)| PluginReceipt {
            manifest: manifest.clone(),
            manifest_digest: sha256(&raw.bytes),
        });
    let record = InstalledReceipt {
        installation: package_store.join(&key),
        store_root: package_store,
        lock_root,
        name: view.name,
        version: view.version,
        kind: match view.kind {
            RegistryKind::Workflow => Shape::Workflow,
            RegistryKind::Plugin => Shape::Plugin,
            RegistryKind::Combined => Shape::Combined,
        },
        package_digest: inspection.digest().into(),
        lock_entry_digest: fingerprint(entry)?,
        workflows,
        plugin,
    };
    record.validate(guard.root(), lockfile_root, entry)?;
    let again = inspect_pinned_package(staged_package)?;
    if again.digest() != record.package_digest
        || again.registry_view(Some(entry.trusted_digest()?))?
            != record.view(IntegrityStatus::Verified)?
    {
        return Err(InstalledError::DigestMismatch);
    }
    if let Some(raw) = raw_plugin {
        require_leaf(staged_package, "noko-plugin.toml", false, &raw)?;
    }
    pin_stage()?;
    guard.require_current_lock()?;
    if Root::open(&record.store_root, true, None)?.identity() != guard.root().identity()
        || Root::open(&record.lock_root, true, None)?.identity() != lockfile_root.identity()
    {
        return Err(InstalledError::DigestMismatch);
    }
    Ok(AdmissionReceiptPublication {
        store_relative_path: admission_receipt_path(&entry.name)?,
        bytes: encode(record)?,
    })
}

pub(super) fn read_receipt(
    store: &Root,
    lockfile_root: &Root,
    entry: &LockEntry,
) -> Result<Option<CapturedReceipt>, InstalledError> {
    let Some(directory) = exact_target(store, DIRECTORY)? else {
        return Ok(None);
    };
    require_private(directory, FileKind::Directory)?;
    let root = store.open_dir(DIRECTORY)?;
    if root.identity() != directory.info.identity {
        return Err(InstalledError::InvalidTrust);
    }
    let file = format!("{}.json", installed_key(&entry.name)?);
    let Some(stat) = exact_target(&root, &file)? else {
        return Ok(None);
    };
    require_private(stat, FileKind::Regular)?;
    let data = capture_leaf(&root, &file, true)?;
    if data.stat != stat {
        return Err(InstalledError::InvalidTrust);
    }
    let record = decode(&data.bytes)?;
    record.validate(store, lockfile_root, entry)?;
    if store.stat_at(DIRECTORY)? != directory {
        return Err(InstalledError::InvalidTrust);
    }
    Ok(Some(CapturedReceipt {
        record,
        directory: root.identity(),
        file: data,
    }))
}

/// A well-formed receipt read without choosing a lock root to trust it with.
/// Lockfile migration decides what its recorded roots and digests still prove.
#[derive(Debug)]
pub(crate) struct StoredReceipt {
    record: InstalledReceipt,
}

impl StoredReceipt {
    pub(crate) fn name(&self) -> &str {
        &self.record.name
    }
    pub(crate) fn store_root(&self) -> &Path {
        &self.record.store_root
    }
    pub(crate) fn lock_root(&self) -> &Path {
        &self.record.lock_root
    }
    pub(crate) fn package_digest(&self) -> &str {
        &self.record.package_digest
    }
    /// Whether this receipt was issued for exactly this lock entry.
    pub(crate) fn binds(&self, entry: &LockEntry) -> Result<bool, InstalledError> {
        Ok(self.record.lock_entry_digest == fingerprint(entry)?)
    }
    /// Canonical bytes of this receipt bound to `entry` in another lock root.
    /// The result must pass the same validation as a freshly captured receipt.
    pub(crate) fn rebound(
        &self,
        store: &Root,
        lockfile_root: &Root,
        entry: &LockEntry,
    ) -> Result<Vec<u8>, InstalledError> {
        let mut record = self.record.clone();
        record.lock_root = lockfile_root.stable_path()?;
        record.lock_entry_digest = fingerprint(entry)?;
        record.validate(store, lockfile_root, entry)?;
        encode(record)
    }
}

/// Every intact receipt of a package store, in file name order. Damaged files
/// prove nothing and are left for ordinary admission to reject.
pub(crate) fn stored_receipts(store: &Root) -> Result<Vec<StoredReceipt>, InstalledError> {
    let Some(directory) = exact_target(store, DIRECTORY)? else {
        return Ok(Vec::new());
    };
    require_private(directory, FileKind::Directory)?;
    let root = store.open_dir(DIRECTORY)?;
    let mut names = root.names_at("")?;
    names.sort();
    let intact = |file: &str| -> Result<InstalledReceipt, InstalledError> {
        require_private(root.stat_at(file)?, FileKind::Regular)?;
        let record = decode(&capture_leaf(&root, file, true)?.bytes)?;
        if format!("{}.json", installed_key(&record.name)?) != file {
            return Err(InstalledError::InvalidTrust);
        }
        Ok(record)
    };
    Ok(names
        .iter()
        .filter(|name| !name.starts_with('.') && name.ends_with(".json"))
        .filter_map(|name| intact(name).ok())
        .map(|record| StoredReceipt { record })
        .collect())
}

fn exact_target(root: &Root, name: &str) -> Result<Option<StatInfo>, InstalledError> {
    match root.stat_at(name) {
        Ok(stat) if root.names_at("")?.iter().any(|entry| entry == name) => Ok(Some(stat)),
        Ok(_) => Err(InstalledError::InvalidTrust),
        Err(error) if missing(&error) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn require_private(stat: StatInfo, kind: FileKind) -> Result<(), InstalledError> {
    if stat.info.kind != kind
        || stat.info.uid != noko_fsafe::current_euid()
        || stat.info.mode & 0o077 != 0
        || (kind == FileKind::Regular && stat.info.nlink != 1)
    {
        return Err(InstalledError::InvalidTrust);
    }
    Ok(())
}

impl InstalledReceipt {
    fn validate(
        &self,
        store: &Root,
        lockfile_root: &Root,
        entry: &LockEntry,
    ) -> Result<(), InstalledError> {
        let key = installed_key(&entry.name)?;
        if !valid_absolute(&self.store_root)
            || !valid_absolute(&self.lock_root)
            || !valid_absolute(&self.installation)
            || self.store_root.as_os_str() != store.stable_path()?.as_os_str()
            || self.lock_root.as_os_str() != lockfile_root.stable_path()?.as_os_str()
            || self.installation.as_os_str() != self.store_root.join(key).as_os_str()
            || self.name != entry.name
            || entry.version.as_deref() != Some(self.version.as_str())
            || self.version.trim().is_empty()
            || self.lock_entry_digest != fingerprint(entry)?
            || self.package_digest != entry.trusted_digest()?
        {
            return Err(InstalledError::InvalidTrust);
        }
        match (self.kind, entry.kind, self.plugin.as_ref()) {
            (Shape::Workflow, PackageKind::Workflow, None)
            | (Shape::Combined, PackageKind::Workflow, Some(_))
            | (Shape::Plugin, PackageKind::Plugin, _)
                if self.kind != Shape::Plugin || self.workflows.is_empty() => {}
            _ => return Err(InstalledError::InvalidTrust),
        }
        let mut ids = BTreeSet::new();
        let mut paths = BTreeSet::new();
        for workflow in &self.workflows {
            if !valid_relative(&workflow.relative_path)
                || noko_workflow::model::WorkflowId::new(&workflow.id).is_err()
                || !ids.insert(&workflow.id)
                || !paths.insert(&workflow.relative_path)
            {
                return Err(InstalledError::InvalidTrust);
            }
        }
        if let Some(plugin) = &self.plugin {
            plugin
                .manifest
                .validate()
                .map_err(|_| InstalledError::InvalidTrust)?;
        }
        Ok(())
    }

    pub(super) fn view(
        &self,
        integrity: IntegrityStatus,
    ) -> Result<PackageManifestView, InstalledError> {
        Ok(PackageManifestView {
            name: self.name.clone(),
            version: self.version.clone(),
            kind: match self.kind {
                Shape::Workflow => RegistryKind::Workflow,
                Shape::Plugin => RegistryKind::Plugin,
                Shape::Combined => RegistryKind::Combined,
            },
            workflows: self
                .workflows
                .iter()
                .map(|entry| WorkflowEntry {
                    id: entry.id.clone(),
                    path: PathBuf::from(&entry.relative_path),
                })
                .collect(),
            integrity,
            plugin_actions: self
                .plugin
                .as_ref()
                .map(|plugin| plugin.manifest.action_bindings())
                .transpose()
                .map_err(|_| InstalledError::InvalidTrust)?
                .unwrap_or_default(),
        })
    }

    pub(super) fn plugin(
        &self,
        scope: PluginScope,
        enabled: bool,
    ) -> Result<PluginEntry, InstalledError> {
        let plugin = self.plugin.as_ref().ok_or(InstalledError::InvalidTrust)?;
        Ok(PluginEntry {
            id: plugin.manifest.id.clone(),
            scope,
            enabled,
            integrity: IntegrityStatus::Mismatch,
            manifest_digest: plugin.manifest_digest,
            actions: plugin
                .manifest
                .action_bindings()
                .map_err(|_| InstalledError::InvalidTrust)?,
        })
    }
}

fn valid_absolute(path: &Path) -> bool {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::RootDir | Component::Normal(_) => normalized.push(component.as_os_str()),
            _ => return false,
        }
    }
    path.is_absolute()
        && path
            .to_str()
            .is_some_and(|value| !value.chars().any(char::is_control))
        && normalized.as_os_str() == path.as_os_str()
}

fn valid_relative(path: &str) -> bool {
    path.is_empty()
        || (path.len() <= 4096
            && noko_fsafe::valid_rel(path)
            && !path.contains(['\\', ':'])
            && !path.chars().any(char::is_control))
}

fn sha256(bytes: &[u8]) -> [u8; 32] {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .try_into()
        .expect("SHA-256 produces 32 bytes")
}

fn canonical<T: Serialize>(value: &T) -> Result<Vec<u8>, InstalledError> {
    let mut value = serde_json::to_value(value).map_err(|_| InstalledError::InvalidTrust)?;
    value.sort_all_objects();
    serde_json::to_vec(&value).map_err(|_| InstalledError::InvalidTrust)
}

fn fingerprint(entry: &LockEntry) -> Result<[u8; 32], InstalledError> {
    let mut entry = entry.clone();
    entry.dependencies.sort();
    entry.plugins.sort();
    Ok(sha256(&canonical(&entry)?))
}

fn encode(record: InstalledReceipt) -> Result<Vec<u8>, InstalledError> {
    let bytes = canonical(&Envelope {
        schema_version: SCHEMA_VERSION,
        digest: sha256(&canonical(&record)?),
        record,
    })?;
    if bytes.len() as u64 > MANIFEST_LIMIT {
        return Err(InstalledError::InvalidTrust);
    }
    Ok(bytes)
}

fn decode(bytes: &[u8]) -> Result<InstalledReceipt, InstalledError> {
    let envelope: Envelope =
        serde_json::from_slice(bytes).map_err(|_| InstalledError::InvalidTrust)?;
    if envelope.schema_version != SCHEMA_VERSION
        || sha256(&canonical(&envelope.record)?) != envelope.digest
        || canonical(&envelope)? != bytes
    {
        return Err(InstalledError::InvalidTrust);
    }
    Ok(envelope.record)
}
