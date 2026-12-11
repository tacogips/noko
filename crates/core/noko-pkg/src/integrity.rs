//! Canonical v1 package integrity and read-only installed-tree inspection.

use crate::plugin_manifest::is_shipped_executable_name;
use crate::{
    archive::{MAX_ENTRIES, MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES},
    legacy_md5::LegacyMd5,
    manifest::{
        MANIFEST_LIMIT, ManifestError, ManifestSource, NOKO_MANIFEST, PLUGIN_MANIFEST,
        PackageManifests, RIELA_MANIFEST, WorkflowManifest, valid_sha256,
    },
};
use icu_normalizer::{ComposingNormalizer, ComposingNormalizerBorrowed};
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use noko_registry::{IntegrityStatus, PackageManifestView, WorkflowEntry};
use ring::digest::{Context, SHA256};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};
#[cfg(unix)]
use {crate::checked_file::CheckedFile, std::io::Read};
const MAX_PATH_BYTES: usize = 4096;
const MAX_DIRECTORY_DEPTH: usize = 128;
const MANIFEST_NAMES: [&str; 3] = [NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST];
const IGNORED_NAMES: [&str; 5] = [".DS_Store", "__MACOSX", ".git", ".hg", ".svn"];

/// The three disjoint manifest shapes bound into the digest.
#[derive(Debug, Clone)]
pub enum Metadata {
    Workflow(Value),
    Plugin(Value),
    Combined { workflow: Value, plugin: Value },
}

impl Metadata {
    pub fn from_manifests(manifests: &PackageManifests) -> Result<Self, IntegrityError> {
        Ok(match (&manifests.workflow, &manifests.plugin) {
            (Some((_, workflow)), Some(plugin)) => Self::Combined {
                workflow: workflow.canonical_metadata()?,
                plugin: plugin.canonical_metadata()?,
            },
            (Some((_, workflow)), None) => Self::Workflow(workflow.canonical_metadata()?),
            (None, Some(plugin)) => Self::Plugin(plugin.canonical_metadata()?),
            (None, None) => {
                return Err(
                    ManifestError::InvalidManifest("package manifest missing".into()).into(),
                );
            }
        })
    }
}

/// An in-memory package file for explicit v1 frame generation.
#[derive(Debug, Clone)]
pub struct PackageFile {
    pub path: String,
    pub executable: bool,
    pub content: Vec<u8>,
}

#[derive(Debug, thiserror::Error)]
pub enum IntegrityError {
    #[error("duplicate normalized path {normalized}: {first_raw} and {second_raw}")]
    DuplicateNormalizedPath {
        normalized: String,
        first_raw: String,
        second_raw: String,
    },
    #[error("invalid relative file path: {0}")]
    InvalidPath(String),
    #[error("unsafe or changing package entry: {0}")]
    UnsafeEntry(String),
    #[error("package inventory exceeds the entry or directory depth bound")]
    InventoryLimit,
    #[error("package file bytes exceed the per-file or total payload bound")]
    PayloadLimit,
    #[error("filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("invalid metadata: {0}")]
    Metadata(#[from] serde_json::Error),
    #[error(transparent)]
    Manifest(#[from] ManifestError),
}

/// A typed inspection whose metadata, workflow entries and file digest came
/// from one descriptor-verified inventory.
#[derive(Debug)]
pub struct PackageInspection {
    manifests: PackageManifests,
    workflows: Vec<WorkflowEntry>,
    digest: String,
    declared_checksum_matches: Option<bool>,
    action_payloads_covered: bool,
}

impl PackageInspection {
    pub fn manifests(&self) -> &PackageManifests {
        &self.manifests
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    /// A self-declared checksum is advisory. It cannot establish verification.
    pub fn declared_checksum_matches(&self) -> Option<bool> {
        self.declared_checksum_matches
    }

    /// Require each package-relative action to have framed regular bytes and
    /// a framed owner-execute bit. Bare action names may reference the host catalog;
    /// command executables must always be included in the package.
    #[must_use]
    pub fn action_payloads_covered(&self) -> bool {
        self.action_payloads_covered
    }

    /// Only a matching independently trusted v1 digest can create a verified
    /// registry view. Keep an intact failed candidate with mismatch status so
    /// the resolver cannot fall through to a lower-ranked installation.
    pub fn registry_view(
        &self,
        trusted_digest: Option<&str>,
    ) -> Result<PackageManifestView, ManifestError> {
        let integrity = match trusted_digest {
            Some(expected)
                if valid_sha256(expected)
                    && expected.eq_ignore_ascii_case(&self.digest)
                    && self.declared_checksum_matches != Some(false)
                    && self.action_payloads_covered() =>
            {
                IntegrityStatus::Verified
            }
            Some(_) => IntegrityStatus::Mismatch,
            None => IntegrityStatus::Unverified,
        };
        self.manifests.make_view(self.workflows.clone(), integrity)
    }
}

/// Inspect a package through a pinned, no-symlink root.
pub fn inspect_package(path: &Path) -> Result<PackageInspection, IntegrityError> {
    let root = open_package(path)?;
    let result = inspect_pinned_package(&root)?;
    if open_package(path)?.identity() != root.identity() {
        return Err(unsafe_entry(path));
    }
    Ok(result)
}

/// Inspect an already pinned installation read-only. Installed callers hold
/// their package lock from before reading the trusted expectation through any
/// use of the resulting view.
pub fn inspect_pinned_package(root: &Root) -> Result<PackageInspection, IntegrityError> {
    with_inventory(root, |source| {
        let mut legacy_plugin_bytes = None;
        let manifests: PackageManifests = PackageManifests::read_with(
            |name| source.contains_key(name),
            |name| -> Result<Vec<u8>, IntegrityError> {
                let entry = &source[name];
                let mut bytes = definition_buffer(entry)?;
                stream_file(root, source, entry, &mut |chunk| {
                    bytes.extend_from_slice(chunk)
                })?;
                if name == PLUGIN_MANIFEST && source.contains_key(RIELA_MANIFEST) {
                    legacy_plugin_bytes = Some(bytes.clone());
                }
                Ok(bytes)
            },
        )?;
        let selected = workflow_files(root, source, &manifests)?;
        let metadata = Metadata::from_manifests(&manifests)?;
        let workflow = manifests.workflow.as_ref();
        let riela = workflow
            .filter(|(source, _)| *source == ManifestSource::Riela)
            .map(|(_, manifest)| RielaDigests::declared(manifest))
            .unwrap_or_default();
        let result = hash_tree(
            root,
            source,
            &metadata,
            &selected,
            riela,
            legacy_plugin_bytes.as_deref(),
        )?;
        // A `sha256:` digest names the Noko v1 digest. Every declared digest
        // must match: one correct value never covers for a wrong one.
        let v1_matches = workflow
            .and_then(|(_, manifest)| manifest.integrity.as_ref())
            .filter(|integrity| integrity.format.is_some())
            .map(|integrity| integrity.digest.eq_ignore_ascii_case(&result.digest));
        let declared_checksum_matches = [v1_matches, result.riela_matches]
            .into_iter()
            .flatten()
            .reduce(|all, next| all && next);
        let action_payloads_covered = action_payloads_covered(root, source, &manifests);
        Ok(PackageInspection {
            manifests,
            workflows: result.workflows,
            digest: result.digest,
            declared_checksum_matches,
            action_payloads_covered,
        })
    })
}

/// Stream explicit metadata and the file inventory of a package directory.
/// Installed verification uses inspection to bind typed manifests and files.
pub fn digest_tree(path: &Path, metadata: &Metadata) -> Result<String, IntegrityError> {
    let root = open_package(path)?;
    let digest = with_inventory(&root, |source| {
        hash_tree(
            &root,
            source,
            metadata,
            &BTreeMap::new(),
            RielaDigests::default(),
            None,
        )
        .map(|result| result.digest)
    })?;
    if open_package(path)?.identity() != root.identity() {
        return Err(unsafe_entry(path));
    }
    Ok(digest)
}

fn unsafe_entry(path: &Path) -> IntegrityError {
    IntegrityError::UnsafeEntry(path.display().to_string())
}

fn open_package(path: &Path) -> Result<Root, IntegrityError> {
    Root::open(path, true, None).map_err(|_| unsafe_entry(path))
}

#[derive(Debug, PartialEq, Eq)]
struct Entry {
    raw: String,
    stat: StatInfo,
}

type Inventory = BTreeMap<String, Entry>;

fn inventory(root: &Root) -> Result<Inventory, IntegrityError> {
    #[derive(Default)]
    struct Walk {
        entries: Inventory,
        visited: usize,
        bytes: u64,
    }

    fn walk(
        root: &Root,
        prefix: &str,
        depth: usize,
        ignored: bool,
        nfc: &ComposingNormalizerBorrowed<'_>,
        seen: &mut Walk,
    ) -> Result<(), IntegrityError> {
        if depth > MAX_DIRECTORY_DEPTH {
            return Err(IntegrityError::InventoryLimit);
        }
        for name in root.names_at("")? {
            seen.visited += 1;
            if seen.visited > MAX_ENTRIES {
                return Err(IntegrityError::InventoryLimit);
            }
            let raw = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            let key = normalized_path(nfc, &raw)?;
            let stat = root.stat_at(&name)?;
            let kind = stat.info.kind;
            match kind {
                FileKind::Directory | FileKind::Regular => {}
                _ => return Err(IntegrityError::UnsafeEntry(raw)),
            }
            let ignored = ignored || IGNORED_NAMES.contains(&name.as_str());
            if !ignored {
                if prefix.is_empty()
                    && MANIFEST_NAMES.contains(&name.as_str())
                    && kind != FileKind::Regular
                {
                    return Err(IntegrityError::UnsafeEntry(raw));
                }
                if let Some(previous) = seen.entries.get(&key) {
                    return Err(IntegrityError::DuplicateNormalizedPath {
                        normalized: key,
                        first_raw: previous.raw.clone(),
                        second_raw: raw,
                    });
                }
                if kind == FileKind::Regular {
                    seen.bytes = seen
                        .bytes
                        .checked_add(stat.info.size)
                        .ok_or(IntegrityError::PayloadLimit)?;
                    if stat.info.size > MAX_ENTRY_BYTES || seen.bytes > MAX_EXPANDED_BYTES {
                        return Err(IntegrityError::PayloadLimit);
                    }
                }
                seen.entries.insert(
                    key,
                    Entry {
                        raw: raw.clone(),
                        stat,
                    },
                );
            }
            if kind == FileKind::Directory {
                let child = root
                    .open_dir(&name)
                    .map_err(|_| IntegrityError::UnsafeEntry(raw.clone()))?;
                if child.identity() != stat.info.identity {
                    return Err(IntegrityError::UnsafeEntry(raw));
                }
                walk(&child, &raw, depth + 1, ignored, nfc, seen)?;
                if root.stat_at(&name)? != stat {
                    return Err(IntegrityError::UnsafeEntry(raw));
                }
            }
        }
        Ok(())
    }

    let mut seen = Walk::default();
    walk(
        root,
        "",
        0,
        false,
        &ComposingNormalizer::new_nfc(),
        &mut seen,
    )?;
    Ok(seen.entries)
}

fn with_inventory<T>(
    root: &Root,
    read: impl FnOnce(&Inventory) -> Result<T, IntegrityError>,
) -> Result<T, IntegrityError> {
    let source_path = root.stable_path()?;
    let source_stat = root.stat_at("")?;
    let source = inventory(root)?;
    let value = read(&source)?;
    if inventory(root)? != source
        || root.stat_at("")? != source_stat
        || root.stable_path()? != source_path
        || open_package(&source_path)?.identity() != root.identity()
    {
        return Err(unsafe_entry(&source_path));
    }
    Ok(value)
}

fn action_payloads_covered(root: &Root, source: &Inventory, manifests: &PackageManifests) -> bool {
    let nfc = ComposingNormalizer::new_nfc();
    let Some(plugin) = manifests.plugin.as_ref() else {
        return true;
    };
    let covered = |executable: &str| {
        let Ok(path) = normalized_path(&nfc, executable) else {
            return false;
        };
        source.get(&path).is_some_and(|entry| {
            framed_file(entry)
                && entry.stat.info.mode & 0o100 != 0
                && root
                    .stat_at(executable)
                    .is_ok_and(|resolved| resolved == entry.stat)
        })
    };
    plugin
        .actions
        .as_deref()
        .unwrap_or_default()
        .iter()
        .all(|action| is_shipped_executable_name(&action.executable) || covered(&action.executable))
        && plugin
            .commands
            .as_deref()
            .unwrap_or_default()
            .iter()
            .all(|command| covered(&command.executable))
}

fn definition_buffer(entry: &Entry) -> Result<Vec<u8>, IntegrityError> {
    if entry.stat.info.size > MANIFEST_LIMIT {
        return Err(ManifestError::Filesystem(FsafeError::TooLarge).into());
    }
    Ok(Vec::with_capacity(entry.stat.info.size as usize))
}

fn workflow_files(
    root: &Root,
    source: &Inventory,
    manifests: &PackageManifests,
) -> Result<BTreeMap<String, PathBuf>, IntegrityError> {
    let root_path = root.stable_path()?;
    let nfc = ComposingNormalizer::new_nfc();
    let mut selected = BTreeMap::new();
    for path in manifests.workflow_paths()? {
        let requested = path.to_str().ok_or_else(|| unsafe_entry(&path))?;
        let directory = root.open_dir(requested)?;
        let directory_path = directory.stable_path()?;
        let relative = directory_path
            .strip_prefix(&root_path)
            .map_err(|_| unsafe_entry(&path))?;
        let path = if relative.as_os_str().is_empty() {
            if directory.identity() != root.identity() {
                return Err(unsafe_entry(&directory_path));
            }
            PathBuf::new()
        } else {
            let relative = relative
                .to_str()
                .ok_or_else(|| unsafe_entry(&directory_path))?;
            let key = normalized_path(&nfc, relative)?;
            let entry = source
                .get(&key)
                .filter(|entry| entry.stat.info.identity == directory.identity())
                .ok_or_else(|| unsafe_entry(&directory_path))?;
            PathBuf::from(&entry.raw)
        };
        let definition = path.join("workflow.json");
        let raw = definition
            .to_str()
            .ok_or_else(|| unsafe_entry(&definition))?;
        let key = normalized_path(&nfc, raw)?;
        if !source
            .get(&key)
            .is_some_and(|entry| entry.stat.info.kind == FileKind::Regular)
        {
            return Err(ManifestError::InvalidManifest(format!(
                "workflow definition missing: {raw}"
            ))
            .into());
        }
        selected.insert(key, path);
    }
    Ok(selected)
}

/// Digests a Riela manifest declares over the Riela payload: for each file in
/// path order, `path:<rel>\n`, the bytes, then `\n`.
#[derive(Default, Clone, Copy)]
struct RielaDigests<'a> {
    md5: Option<&'a str>,
    sha256: Option<&'a str>,
}

impl<'a> RielaDigests<'a> {
    fn declared(manifest: &'a WorkflowManifest) -> Self {
        Self {
            md5: manifest.checksum.as_deref(),
            sha256: manifest
                .integrity
                .as_ref()
                .filter(|integrity| integrity.format.is_none())
                .map(|integrity| integrity.digest.as_str()),
        }
    }
}

struct RielaPayload<'a> {
    md5: Option<(LegacyMd5, &'a str)>,
    sha256: Option<(Context, &'a str)>,
}

impl<'a> RielaPayload<'a> {
    fn new(declared: RielaDigests<'a>) -> Self {
        Self {
            md5: declared.md5.map(|expected| (LegacyMd5::new(), expected)),
            sha256: declared
                .sha256
                .map(|expected| (Context::new(&SHA256), expected)),
        }
    }

    fn is_declared(&self) -> bool {
        self.md5.is_some() || self.sha256.is_some()
    }

    fn update(&mut self, bytes: &[u8]) {
        if let Some((md5, _)) = &mut self.md5 {
            md5.update(bytes);
        }
        if let Some((sha256, _)) = &mut self.sha256 {
            sha256.update(bytes);
        }
    }

    fn matches(self) -> Option<bool> {
        let md5 = self.md5.map(|(md5, expected)| md5.matches(expected));
        let sha256 = self.sha256.map(|(hash, expected)| {
            digest_hex(hash)
                .strip_prefix("sha256:")
                .is_some_and(|actual| actual.eq_ignore_ascii_case(expected))
        });
        [md5, sha256]
            .into_iter()
            .flatten()
            .reduce(|all, next| all && next)
    }
}

struct TreeHash {
    digest: String,
    riela_matches: Option<bool>,
    workflows: Vec<WorkflowEntry>,
}

fn hash_tree(
    root: &Root,
    source: &Inventory,
    metadata: &Metadata,
    selected: &BTreeMap<String, PathBuf>,
    riela: RielaDigests<'_>,
    plugin_bytes: Option<&[u8]>,
) -> Result<TreeHash, IntegrityError> {
    let mut hash = Context::new(&SHA256);
    let files = source.values().filter(|entry| framed_file(entry)).count();
    frame_header(metadata, files, &mut |bytes| hash.update(bytes))?;
    let mut riela = RielaPayload::new(riela);
    let mut workflows = Vec::new();
    let mut ids = BTreeSet::new();
    for (path, entry) in source {
        if entry.stat.info.kind != FileKind::Regular {
            continue;
        }
        let framed = framed_file(entry);
        let mut old = Some(&mut riela).filter(|riela| {
            riela.is_declared() && !entry.raw.split('/').any(|part| part == RIELA_MANIFEST)
        });
        if !framed && old.is_none() {
            continue;
        }
        if framed {
            let info = entry.stat.info;
            file_header(path, info.mode & 0o100 != 0, info.size, &mut |bytes| {
                hash.update(bytes)
            });
        }
        if let Some(payload) = &mut old {
            payload.update(b"path:");
            payload.update(entry.raw.as_bytes());
            payload.update(b"\n");
        }
        let directory = selected.get(path);
        let mut definition = directory.map(|_| definition_buffer(entry)).transpose()?;
        let mut emit = |bytes: &[u8]| {
            if framed {
                hash.update(bytes);
            }
            if let Some(payload) = &mut old {
                payload.update(bytes);
            }
            if let Some(definition) = &mut definition {
                definition.extend_from_slice(bytes);
            }
        };
        if let Some(bytes) = plugin_bytes.filter(|_| entry.raw == PLUGIN_MANIFEST) {
            emit(bytes);
        } else {
            stream_file(root, source, entry, &mut emit)?;
        }
        if let Some(payload) = old {
            payload.update(b"\n");
        }
        if let Some((directory, bytes)) = directory.zip(definition) {
            let workflow =
                noko_workflow::inherit::riela::authored_identity(&bytes).map_err(|error| {
                    ManifestError::InvalidManifest(format!("invalid workflow definition: {error}"))
                })?;
            let id = workflow.id.as_str().to_owned();
            if !ids.insert(id.clone()) {
                return Err(
                    ManifestError::InvalidManifest("duplicate workflow identifier".into()).into(),
                );
            }
            workflows.push(WorkflowEntry {
                id,
                path: directory.clone(),
            });
        }
    }
    Ok(TreeHash {
        digest: digest_hex(hash),
        riela_matches: riela.matches(),
        workflows,
    })
}

fn framed_file(entry: &Entry) -> bool {
    entry.stat.info.kind == FileKind::Regular && !MANIFEST_NAMES.contains(&entry.raw.as_str())
}

fn stream_file(
    root: &Root,
    source: &Inventory,
    entry: &Entry,
    emit: &mut impl FnMut(&[u8]),
) -> Result<(), IntegrityError> {
    #[cfg(unix)]
    {
        let (parent_path, leaf) = noko_fsafe::split_leaf(&entry.raw)?;
        let parent = root.open_dir(&parent_path)?;
        if !parent_path.is_empty() {
            let key = normalized_path(&ComposingNormalizer::new_nfc(), &parent_path)?;
            let actual = parent.stat_at("")?;
            if !source.get(&key).is_some_and(|record| record.stat == actual) {
                return Err(IntegrityError::UnsafeEntry(entry.raw.clone()));
            }
        }
        let mut file = CheckedFile::open(&parent, &leaf, entry.stat)?;
        let mut remaining = file.size();
        let mut buffer = [0_u8; 64 * 1024];
        while remaining != 0 {
            let take = remaining.min(buffer.len() as u64) as usize;
            let chunk = &mut buffer[..take];
            file.file
                .read_exact(chunk)
                .map_err(|source| FsafeError::Io {
                    op: "stream package file",
                    path: entry.raw.clone(),
                    source,
                })?;
            emit(chunk);
            remaining -= take as u64;
        }
        file.verify(&parent, &leaf)?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let _ = (root, source, entry, emit);
        Err(FsafeError::Unsupported.into())
    }
}

fn normalized_path(
    nfc: &ComposingNormalizerBorrowed<'_>,
    raw: &str,
) -> Result<String, IntegrityError> {
    if raw.len() > MAX_PATH_BYTES || raw.contains('\\') || !noko_fsafe::valid_rel(raw) {
        return Err(IntegrityError::InvalidPath(raw.into()));
    }
    let normalized = nfc.normalize(raw).into_owned();
    if normalized.len() > MAX_PATH_BYTES {
        return Err(IntegrityError::InvalidPath(raw.into()));
    }
    Ok(normalized)
}

fn frame_header(
    metadata: &Metadata,
    count: usize,
    emit: &mut impl FnMut(&[u8]),
) -> Result<(), IntegrityError> {
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Wrapper<'a> {
        package_shape: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        plugin_manifest: Option<&'a Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        workflow_manifest: Option<&'a Value>,
    }
    let (shape, workflow, plugin) = match metadata {
        Metadata::Workflow(value) => ("workflow", Some(value), None),
        Metadata::Plugin(value) => ("plugin", None, Some(value)),
        Metadata::Combined { workflow, plugin } => ("combined", Some(workflow), Some(plugin)),
    };
    let mut meta = serde_json::to_value(Wrapper {
        package_shape: shape,
        plugin_manifest: plugin,
        workflow_manifest: workflow,
    })?;
    meta.sort_all_objects();
    let bytes = serde_json::to_vec(&meta)?;
    emit(b"noko-pkg-sha256-v1\0meta\0");
    emit(&(bytes.len() as u64).to_be_bytes());
    emit(&bytes);
    emit(b"files\0");
    emit(&(count as u64).to_be_bytes());
    Ok(())
}

fn file_header(path: &str, executable: bool, length: u64, emit: &mut impl FnMut(&[u8])) {
    emit(b"file\0");
    emit(&(path.len() as u64).to_be_bytes());
    emit(path.as_bytes());
    emit(&[u8::from(executable)]);
    emit(&length.to_be_bytes());
}

fn emit_frame(
    metadata: &Metadata,
    files: &[PackageFile],
    mut emit: impl FnMut(&[u8]),
) -> Result<(), IntegrityError> {
    if files.len() > MAX_ENTRIES {
        return Err(IntegrityError::InventoryLimit);
    }
    let nfc = ComposingNormalizer::new_nfc();
    let mut normalized = BTreeMap::new();
    for file in files {
        let path = normalized_path(&nfc, &file.path)?;
        if let Some(previous) = normalized.insert(path.clone(), file) {
            return Err(IntegrityError::DuplicateNormalizedPath {
                normalized: path,
                first_raw: previous.path.clone(),
                second_raw: file.path.clone(),
            });
        }
    }
    frame_header(metadata, normalized.len(), &mut emit)?;
    for (path, file) in normalized {
        file_header(&path, file.executable, file.content.len() as u64, &mut emit);
        emit(&file.content);
    }
    Ok(())
}

fn digest_hex(hash: Context) -> String {
    let digest = hash.finish();
    let mut output = String::with_capacity(7 + digest.as_ref().len() * 2);
    output.push_str("sha256:");
    crate::hex::append_hex(&mut output, digest.as_ref());
    output
}

/// Return the v1 digest from an explicitly supplied metadata and file fixture.
pub fn digest(metadata: &Metadata, files: &[PackageFile]) -> Result<String, IntegrityError> {
    let mut hash = Context::new(&SHA256);
    emit_frame(metadata, files, |bytes| hash.update(bytes))?;
    Ok(digest_hex(hash))
}

/// Produce exact v1 frame bytes for independent vector testing.
pub fn frame(metadata: &Metadata, files: &[PackageFile]) -> Result<Vec<u8>, IntegrityError> {
    let mut result = Vec::new();
    emit_frame(metadata, files, |bytes| result.extend_from_slice(bytes))?;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::{Metadata, PackageFile, digest};
    use serde_json::json;

    #[test]
    fn workflow_vector_and_nfc_collision() {
        let meta = Metadata::Workflow(
            json!({"kind":"workflow", "name":"fixture", "version":"1.0.0", "workflowDirectory":"flows"}),
        );
        let files = vec![
            PackageFile {
                path: "café.txt".into(),
                executable: false,
                content: b"hello\n".to_vec(),
            },
            PackageFile {
                path: "bin/list".into(),
                executable: true,
                content: b"fixture\n".to_vec(),
            },
            PackageFile {
                path: "empty".into(),
                executable: false,
                content: vec![],
            },
        ];
        assert_eq!(
            digest(&meta, &files).unwrap(),
            "sha256:49a7cf87893d3073faee8168e724f52cce3e96084ab2ac806eb736a8e32f79a2"
        );
        let mut duplicate = files.clone();
        duplicate.push(PackageFile {
            path: "cafe\u{301}.txt".into(),
            executable: false,
            content: vec![],
        });
        assert!(digest(&meta, &duplicate).is_err());
    }
    #[test]
    fn plugin_and_combined_independent_vectors() {
        let workflow = json!({"kind":"workflow", "name":"fixture", "version":"1.0.0", "workflowDirectory":"flows"});
        let plugin = json!({"id":"fixture", "name":"Fixture", "version":"1.0.0", "min_noko_version":"0.1.0", "platforms":["darwin-arm64"], "actions":[{"name":"list", "executable":"bin/list", "workflow_ids":["noko/fixture-list"], "host_scopes":["read"], "args":["--mode", "info"]}]});
        let files = vec![
            PackageFile {
                path: "café.txt".into(),
                executable: false,
                content: b"hello\n".to_vec(),
            },
            PackageFile {
                path: "bin/list".into(),
                executable: true,
                content: b"fixture\n".to_vec(),
            },
            PackageFile {
                path: "empty".into(),
                executable: false,
                content: vec![],
            },
        ];
        assert_eq!(
            digest(&Metadata::Plugin(plugin.clone()), &files).unwrap(),
            "sha256:e97acd4565348fcee7a81680d16900e349323bc0ab9eaa4dfcf9c9d6c9ea90de"
        );
        assert_eq!(
            digest(&Metadata::Combined { workflow, plugin }, &files).unwrap(),
            "sha256:4b44bcf06731d78978f253261567d2d059062c6ed35b438f7dbc9015251fa2ca"
        );
    }
}
