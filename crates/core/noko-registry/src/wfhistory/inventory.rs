//! Descriptor-relative workflow ownership inventory.
mod shared;
use super::{
    chunks::sha256,
    identity::{BundleIdentity, HistorySourceKind},
};
use noko_dirtxn::pinfs::Detached;
use noko_fsafe::{FileKind, FsafeError, Root};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Component, Path},
};

/// An inventory failure; invalid declarations and unstable roots fail closed.
#[derive(Debug, thiserror::Error)]
pub enum InventoryError {
    #[error("inventory filesystem error: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("invalid inventory JSON: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid or inconsistent workflow inventory")]
    Invalid,
}

/// Metadata persisted for an owned file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FileMetadata {
    pub relative_path: String,
    pub content_digest: String,
    pub byte_count: usize,
    pub artifact_kind: String,
    pub executable: bool,
}

/// Captured file bytes and their normalized metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InventoryFile {
    pub metadata: FileMetadata,
    pub bytes: Vec<u8>,
}

/// Owned and unowned files under the pinned ownership root.
#[derive(Debug, Clone)]
pub struct BundleInventory {
    pub target: BundleIdentity,
    pub files: Vec<InventoryFile>,
    pub unowned_files: Vec<InventoryFile>,
    pub bundle_digest: String,
}

impl BundleInventory {
    /// Recapture through the pinned ownership root and reject any source drift.
    ///
    /// Both owned and unowned files are compared, including their bytes and
    /// executable metadata, so changes are detected between capture and use.
    pub fn verify_unchanged(&self, root: &Root) -> Result<(), InventoryError> {
        let current = inventory(self.target.clone(), root)?;
        if current.files != self.files
            || current.unowned_files != self.unowned_files
            || current.bundle_digest != self.bundle_digest
        {
            return Err(InventoryError::Invalid);
        }
        Ok(())
    }
}

fn valid_path(s: &str) -> bool {
    !s.is_empty()
        && !s.contains('\\')
        && s.split('/').all(|v| !v.is_empty() && v != "." && v != "..")
}
fn artifact(path: &str) -> &'static str {
    if path.ends_with("workflow.json") {
        "workflow-definition"
    } else if path.starts_with("nodes/") || path.contains("/nodes/") {
        "node"
    } else if path.contains("prompt") {
        "prompt"
    } else if path.ends_with("mock-scenario.json") {
        "mock-scenario"
    } else if path.ends_with("EXPECTED_RESULTS.md") {
        "expected-results"
    } else if path.ends_with("riela-package.json") || path.ends_with("noko-package.json") {
        "package-metadata"
    } else {
        "owned-artifact"
    }
}
fn references(value: &Value, out: &mut Vec<(String, bool)>) {
    match value {
        Value::Object(map) => {
            for (key, child) in map {
                let directory = matches!(
                    key.as_str(),
                    "workflowDirectory" | "nestedWorkflowDirectory"
                );
                let file = matches!(
                    key.as_str(),
                    "nodeFile"
                        | "stepFile"
                        | "promptTemplateFile"
                        | "systemPromptTemplateFile"
                        | "sessionStartPromptTemplateFile"
                        | "scriptPath"
                        | "containerfilePath"
                        | "sourcePath"
                );
                if (directory || file)
                    && let Some(path) = child.as_str()
                {
                    out.push((path.to_owned(), directory));
                }
                references(child, out);
            }
        }
        Value::Array(values) => {
            for child in values {
                references(child, out);
            }
        }
        _ => (),
    }
}

fn validate_target(target: &BundleIdentity) -> Result<(), InventoryError> {
    let safe_id = !target.workflow_id.is_empty()
        && target.workflow_id.len() <= 128
        && target
            .workflow_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    let normal = |path: &str| path == "/" || path.strip_prefix('/').is_some_and(valid_path);
    let workflow = Path::new(&target.workflow_directory);
    let ownership = Path::new(&target.ownership_root);
    if !safe_id
        || !normal(&target.workflow_directory)
        || !normal(&target.ownership_root)
        || !workflow.starts_with(ownership)
    {
        return Err(InventoryError::Invalid);
    }
    match &target.package_directory {
        Some(package)
            if normal(package)
                && package == &target.ownership_root
                && target.source_kind == HistorySourceKind::InstalledPackage
                && !target.source_mutable => {}
        None if target.source_kind != HistorySourceKind::InstalledPackage => {}
        _ => return Err(InventoryError::Invalid),
    }
    Ok(())
}

/// Compute the reference canonical bundle digest from sorted metadata.
pub fn bundle_digest(
    target: &BundleIdentity,
    files: &[FileMetadata],
) -> Result<String, InventoryError> {
    validate_target(target)?;
    if files.iter().any(|file| {
        file.content_digest.len() != 64
            || !file
                .content_digest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || !matches!(
                file.artifact_kind.as_str(),
                "workflow-definition"
                    | "node"
                    | "prompt"
                    | "nested-workflow"
                    | "mock-scenario"
                    | "expected-results"
                    | "package-metadata"
                    | "shared-node"
                    | "owned-artifact"
            )
    }) || files
        .windows(2)
        .any(|v| v[0].relative_path >= v[1].relative_path)
        || files.iter().any(|v| !valid_path(&v.relative_path))
    {
        return Err(InventoryError::Invalid);
    }
    let mut input = json!({"schemaVersion":1,"workflowId":target.workflow_id,"sourceScope":target.source_scope,"sourceKind":target.source_kind,"workflowDirectory":target.workflow_directory,"ownershipRoot":target.ownership_root,"files":files});
    let obj = input.as_object_mut().ok_or(InventoryError::Invalid)?;
    for (key, value) in [
        ("packageDirectory", &target.package_directory),
        ("packageName", &target.package_name),
        ("packageVersion", &target.package_version),
        ("workflowContractVersion", &target.workflow_contract_version),
    ] {
        if let Some(value) = value {
            obj.insert(key.to_owned(), json!(value));
        }
    }
    input.sort_all_objects();
    Ok(sha256(&serde_json::to_vec(&input)?))
}

/// Capture and classify the ownership tree using a pinned, no-follow root.
pub fn inventory(target: BundleIdentity, root: &Root) -> Result<BundleInventory, InventoryError> {
    validate_target(&target)?;
    let ownership = Path::new(&target.ownership_root);
    let workflow = Path::new(&target.workflow_directory);
    if !ownership.is_absolute()
        || !workflow.is_absolute()
        || ownership
            .components()
            .chain(workflow.components())
            .any(|c| !matches!(c, Component::RootDir | Component::Normal(_)))
    {
        return Err(InventoryError::Invalid);
    }
    if Root::open(ownership, true, None)?.identity() != root.identity() {
        return Err(InventoryError::Invalid);
    }
    let prefix = workflow
        .strip_prefix(ownership)
        .map_err(|_| InventoryError::Invalid)?
        .to_str()
        .ok_or(InventoryError::Invalid)?;
    if !prefix.is_empty() && !valid_path(prefix) {
        return Err(InventoryError::Invalid);
    }
    let tmp = std::env::temp_dir()
        .canonicalize()
        .map_err(|_| InventoryError::Invalid)?;
    let ownership = ownership.to_path_buf();
    let detached = Detached::create(&tmp)?;
    let result = (|| {
        if detached.path().starts_with(&ownership) || ownership.starts_with(detached.path()) {
            return Err(InventoryError::Invalid);
        }
        root.copy_tree("", detached.root(), "capture")?;
        let capture = detached.root().open_dir("capture")?;
        extract(target, root, &capture, detached.root())
    })();
    let cleanup = detached.close();
    match (result, cleanup) {
        (Ok(value), Ok(())) => Ok(value),
        (Err(error), _) => Err(error),
        (_, Err(error)) => Err(error.into()),
    }
}

fn extract(
    target: BundleIdentity,
    original: &Root,
    root: &Root,
    detached: &Root,
) -> Result<BundleInventory, InventoryError> {
    let ownership = Path::new(&target.ownership_root);
    let workflow = Path::new(&target.workflow_directory);
    let prefix = workflow
        .strip_prefix(ownership)
        .map_err(|_| InventoryError::Invalid)?
        .to_str()
        .ok_or(InventoryError::Invalid)?;
    let workflow_path = if prefix.is_empty() {
        "workflow.json".to_owned()
    } else {
        format!("{prefix}/workflow.json")
    };
    let entries = root.inventory()?;
    let mut all = BTreeMap::new();
    for entry in &entries {
        if entry.info.kind != FileKind::Regular {
            continue;
        }
        if !valid_path(&entry.path) {
            return Err(InventoryError::Invalid);
        }
        let bytes = root.read_file(&entry.path, u64::MAX - 1)?;
        let metadata = FileMetadata {
            relative_path: entry.path.clone(),
            content_digest: sha256(&bytes),
            byte_count: bytes.len(),
            artifact_kind: artifact(&entry.path).to_owned(),
            executable: entry.info.mode & 0o111 != 0,
        };
        all.insert(entry.path.clone(), InventoryFile { metadata, bytes });
    }
    if !all.contains_key(&workflow_path) {
        return Err(InventoryError::Invalid);
    }
    let mut owned = BTreeSet::new();
    let mut declarations = BTreeMap::new();
    let mut queue = vec![(workflow_path.clone(), prefix.to_owned())];
    owned.insert(workflow_path.clone());
    declarations.insert(workflow_path.clone(), prefix.to_owned());
    while let Some((path, base)) = queue.pop() {
        if !path.ends_with(".json") {
            continue;
        }
        let value: Value =
            serde_json::from_slice(&all.get(&path).ok_or(InventoryError::Invalid)?.bytes)?;
        let mut refs = Vec::new();
        references(&value, &mut refs);
        for (reference, directory) in refs {
            if !valid_path(&reference) {
                return Err(InventoryError::Invalid);
            }
            let rel = if base.is_empty() {
                reference
            } else {
                format!("{base}/{reference}")
            };
            let matches: Vec<_> = if directory {
                all.keys()
                    .filter(|p| p.starts_with(&format!("{rel}/")))
                    .cloned()
                    .collect()
            } else if all.contains_key(&rel) {
                vec![rel.clone()]
            } else {
                Vec::new()
            };
            if matches.is_empty() {
                return Err(InventoryError::Invalid);
            }
            let next_base = if directory { &rel } else { &base };
            for found in matches {
                if declarations
                    .get(&found)
                    .is_some_and(|existing| existing != next_base)
                {
                    return Err(InventoryError::Invalid);
                }
                declarations.insert(found.clone(), next_base.clone());
                if owned.insert(found.clone()) {
                    queue.push((found, next_base.clone()));
                }
            }
        }
    }
    for path in all.keys() {
        let local = if prefix.is_empty() {
            Some(path.as_str())
        } else {
            path.strip_prefix(&format!("{prefix}/"))
        };
        if local.is_some_and(|p| {
            p == "EXPECTED_RESULTS.md"
                || (!p.contains('/') && p.starts_with("mock-scenario") && p.ends_with(".json"))
        }) || (target.package_directory.is_some()
            && matches!(path.as_str(), "riela-package.json" | "noko-package.json"))
        {
            owned.insert(path.clone());
        }
    }
    // Recheck the complete tree and configured root after reading; no path is reopened through a symlink.
    let after = root.inventory()?;
    if entries.len() != after.len()
        || entries.iter().zip(&after).any(|(a, b)| {
            a.path != b.path
                || a.info.identity != b.info.identity
                || a.info.size != b.info.size
                || a.info.mode != b.info.mode
        })
        || Root::open(ownership, true, None)?.identity() != original.identity()
    {
        return Err(InventoryError::Invalid);
    }
    let dependencies = shared::collect(
        &target,
        original,
        detached,
        &all.get(&workflow_path)
            .ok_or(InventoryError::Invalid)?
            .bytes,
    )?;
    let (mut files, unowned_files): (Vec<_>, Vec<_>) = all
        .into_values()
        .partition(|file| owned.contains(&file.metadata.relative_path));
    files.extend(dependencies);
    files.sort_by(|a, b| a.metadata.relative_path.cmp(&b.metadata.relative_path));
    let digest = bundle_digest(
        &target,
        &files.iter().map(|f| f.metadata.clone()).collect::<Vec<_>>(),
    )?;
    Ok(BundleInventory {
        target,
        files,
        unowned_files,
        bundle_digest: digest,
    })
}
