//! Registry index decoding, verified generation, and atomic updates.

use crate::{
    integrity::{IntegrityError, PackageInspection, inspect_pinned_package},
    manifest::{
        EnvironmentVariable, ManifestError, ManifestIntegrity, NOKO_MANIFEST, PLUGIN_MANIFEST,
        RIELA_MANIFEST, WorkflowSelection, valid_package_name, valid_sha256,
    },
    registries::{INDEX_NAME, github_repository, stat_optional, valid_registry_id},
};
use noko_dirtxn::pinfs::PinnedRoot;
use noko_fsafe::{FileKind, FsafeError, Root};
use noko_registry::{IntegrityStatus, PackageKind};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::BTreeSet, path::Path};
use url::Url;

pub(crate) const INDEX_LIMIT: u64 = 16 * 1024 * 1024;
const RECORD_LIMIT: u64 = 1024 * 1024;
pub(crate) const PACKAGE_LIMIT: usize = 100_000;

/// Registry index or publication validation failure.
#[derive(Debug, thiserror::Error)]
pub enum IndexError {
    #[error("registry index is stale")]
    Stale,
    #[error("invalid registry index: {0}")]
    Invalid(String),
    #[error("registry index exceeds its read or output limit")]
    TooLarge,
    #[error("invalid package publication record for {0}")]
    InvalidPublication(String),
    #[error("package integrity digest mismatch for {0}")]
    DigestMismatch(String),
    #[error("registry package {0} does not contain a checked archive URL and SHA-256")]
    MissingArchive(String),
    #[error("multiple archive entries for package {0}")]
    AmbiguousArchive(String),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Integrity(#[from] IntegrityError),
    #[error(transparent)]
    Manifest(#[from] ManifestError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

/// Shared identity and trusted digest fields of a registry publication record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PublicationRecord {
    pub package_name: String,
    pub registry_id: String,
    pub source_path: String,
    pub checksum: String,
}

impl PublicationRecord {
    /// Construct the record fields consumed by the plugin-only index verifier.
    pub fn new(package_name: &str, registry_id: &str, checksum: &str) -> Result<Self, IndexError> {
        if !valid_package_name(package_name)
            || !valid_registry_id(registry_id)
            || !valid_v1_record_checksum(checksum)
        {
            return Err(IndexError::InvalidPublication(package_name.to_owned()));
        }
        Ok(Self {
            package_name: package_name.to_owned(),
            registry_id: registry_id.to_owned(),
            source_path: format!("packages/{}", package_filesystem_key(package_name)),
            checksum: checksum.to_owned(),
        })
    }
}

fn valid_v1_record_checksum(checksum: &str) -> bool {
    valid_sha256(checksum) && !checksum.bytes().any(|byte| byte.is_ascii_uppercase())
}

/// Legacy package-key mapping shared with registry publishing and release assets.
pub fn package_filesystem_key(value: &str) -> String {
    use std::fmt::Write;
    let mut key = String::new();
    for ch in value.chars() {
        if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_') {
            key.push(ch);
        } else {
            write!(&mut key, "%{:02X}", u32::from(ch)).expect("writing to String cannot fail");
        }
    }
    key
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RegistryIdentity {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum IndexKind {
    #[default]
    Workflow,
    #[serde(alias = "node-addon")]
    Plugin,
    Combined,
}

impl IndexKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Workflow => "workflow",
            Self::Plugin => "plugin",
            Self::Combined => "combined",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum IndexChecksum {
    Text(String),
    Legacy { algorithm: String, value: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IndexWorkflow {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndexPlugin {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content_digest: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution: Option<Value>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub capabilities: Vec<Value>,
}

impl IndexPlugin {
    pub fn execution_kind(&self) -> Option<&str> {
        self.execution.as_ref()?.get("kind")?.as_str()
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndexPackage {
    pub name: String,
    pub directory: String,
    #[serde(
        default,
        rename = "archiveURL",
        skip_serializing_if = "Option::is_none"
    )]
    pub archive_url: Option<String>,
    #[serde(
        default,
        rename = "archiveSHA256",
        skip_serializing_if = "Option::is_none"
    )]
    pub archive_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default)]
    pub kind: IndexKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub backends: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workflow: Option<IndexWorkflow>,
    #[serde(default, rename = "workflowIds")]
    pub workflow_ids: Vec<String>,
    #[serde(default)]
    pub required_environment: Vec<Value>,
    #[serde(default)]
    pub dependencies: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum: Option<IndexChecksum>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum_algorithm: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub integrity: Option<Value>,
    #[serde(default)]
    pub plugins: Vec<IndexPlugin>,
    #[serde(default)]
    pub addons: Vec<IndexPlugin>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegistryIndex {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema_version: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub registry: Option<RegistryIdentity>,
    pub packages: Vec<IndexPackage>,
}

fn safe_directory(path: &str) -> bool {
    (path == "." || noko_fsafe::valid_rel(path))
        && !path.contains(['\\', ':'])
        && !path.chars().any(char::is_control)
}

/// Decode both current generated and external published indexes while ignoring unknown keys.
pub fn read_subset(bytes: &[u8]) -> Result<RegistryIndex, IndexError> {
    if bytes.len() as u64 > INDEX_LIMIT {
        return Err(IndexError::TooLarge);
    }
    let index: RegistryIndex = serde_json::from_slice(bytes)?;
    if index.packages.len() > PACKAGE_LIMIT {
        return Err(IndexError::TooLarge);
    }
    for package in &index.packages {
        if !valid_package_name(&package.name) || !safe_directory(&package.directory) {
            return Err(IndexError::Invalid(format!(
                "unsafe package name or directory {}",
                package.name
            )));
        }
    }
    Ok(index)
}

/// An HTTPS archive location with a digest of the archive bytes, independent of the package.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArchiveEntry {
    pub package_name: String,
    pub archive_url: Url,
    pub archive_sha256: String,
}

#[derive(Deserialize)]
struct ArchiveSubset {
    packages: Vec<ArchiveWire>,
}

#[derive(Deserialize)]
struct ArchiveWire {
    name: String,
    #[serde(rename = "archiveURL")]
    archive_url: Option<String>,
    #[serde(rename = "archiveSHA256")]
    archive_sha256: Option<String>,
}

fn checked_archive_entry(
    name: &str,
    url: Option<&str>,
    sha: Option<&str>,
) -> Result<ArchiveEntry, IndexError> {
    let missing = || IndexError::MissingArchive(name.to_owned());
    if !valid_package_name(name) {
        return Err(IndexError::Invalid(format!("unsafe package name {name}")));
    }
    let raw = url.ok_or_else(missing)?;
    let authority = raw
        .strip_prefix("https://")
        .and_then(|rest| rest.split(['/', '?', '#']).next())
        .ok_or_else(missing)?;
    let archive_url = Url::parse(raw).map_err(|_| missing())?;
    if authority.is_empty()
        || authority.contains('@')
        || !archive_url.username().is_empty()
        || archive_url.password().is_some()
        || archive_url.host_str().is_none()
        || archive_url.fragment().is_some()
    {
        return Err(missing());
    }
    let sha = sha.ok_or_else(missing)?;
    let hex = sha.strip_prefix("sha256:").unwrap_or(sha);
    if hex.len() != 64 || !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(missing());
    }
    Ok(ArchiveEntry {
        package_name: name.to_owned(),
        archive_url,
        archive_sha256: format!("sha256:{}", hex.to_ascii_lowercase()),
    })
}

/// Read advertised checked archive entries. Index entries with no archive are skipped.
pub fn read_archive_entries(bytes: &[u8]) -> Result<Vec<ArchiveEntry>, IndexError> {
    if bytes.len() as u64 > INDEX_LIMIT {
        return Err(IndexError::TooLarge);
    }
    let wire: ArchiveSubset = serde_json::from_slice(bytes)?;
    if wire.packages.len() > PACKAGE_LIMIT {
        return Err(IndexError::TooLarge);
    }
    let mut result = Vec::new();
    let mut seen = BTreeSet::new();
    for package in wire.packages {
        if package.archive_url.is_none() && package.archive_sha256.is_none() {
            continue;
        }
        if !seen.insert(package.name.clone()) {
            return Err(IndexError::AmbiguousArchive(package.name));
        }
        result.push(checked_archive_entry(
            &package.name,
            package.archive_url.as_deref(),
            package.archive_sha256.as_deref(),
        )?);
    }
    Ok(result)
}

impl RegistryIndex {
    /// Resolve the matching package's exact checked archive fields, without falling through duplicates.
    pub fn archive_entry(&self, name: &str) -> Result<Option<ArchiveEntry>, IndexError> {
        let mut matched = self.packages.iter().filter(|item| item.name == name);
        let Some(item) = matched.next() else {
            return Ok(None);
        };
        if matched.next().is_some() {
            return Err(IndexError::AmbiguousArchive(name.to_owned()));
        }
        checked_archive_entry(
            name,
            item.archive_url.as_deref(),
            item.archive_sha256.as_deref(),
        )
        .map(Some)
    }
}

/// Generate a deterministic index from pinned package roots and verified declarations.
pub fn generate_index(
    registry_root: &Path,
    registry_id: &str,
    registry_url: Option<&str>,
) -> Result<RegistryIndex, IndexError> {
    let pinned = PinnedRoot::open_from_slash(registry_root, false, None)?;
    let index = generate_pinned(pinned.root(), registry_id, registry_url)?;
    pinned.require_configured_path_identity()?;
    Ok(index)
}

fn generate_pinned(
    root: &Root,
    registry_id: &str,
    registry_url: Option<&str>,
) -> Result<RegistryIndex, IndexError> {
    if !valid_registry_id(registry_id)
        || registry_url.is_some_and(|url| github_repository(url).is_none())
    {
        return Err(IndexError::Invalid(
            "invalid registry identity or URL".to_owned(),
        ));
    }
    let packages = gather_packages(root, |directory, package| {
        let declared = expected_digest(root, registry_id, directory, &package)?;
        let view = package.registry_view(Some(&declared))?;
        if view.integrity != IntegrityStatus::Verified {
            return Err(IndexError::DigestMismatch(view.name));
        }
        let mut indexed = package_summary(directory, &package)?;
        indexed.integrity = Some(serde_json::to_value(ManifestIntegrity {
            algorithm: "sha256".to_owned(),
            format: Some(crate::manifest::INTEGRITY_FORMAT.to_owned()),
            digest: declared,
            signatures: package
                .manifests()
                .workflow
                .as_ref()
                .and_then(|(_, workflow)| workflow.integrity.as_ref())
                .and_then(|integrity| integrity.signatures.clone()),
        })?);
        if let (Some(base), Some(version)) = (registry_url, indexed.version.as_deref()) {
            let asset = release_archive_name(&indexed.name, version)?;
            if let Some(sha) = release_archive_digest(root, version, &asset)? {
                indexed.archive_url =
                    Some(release_archive_url(base, &indexed.name, version)?.to_string());
                indexed.archive_sha256 = Some(sha);
            }
        }
        Ok(indexed)
    })?;
    Ok(RegistryIndex {
        schema_version: Some(1),
        registry: Some(RegistryIdentity {
            id: registry_id.to_owned(),
            url: registry_url.map(str::to_owned),
        }),
        packages,
    })
}

fn expected_digest(
    root: &Root,
    registry: &str,
    directory: &str,
    package: &PackageInspection,
) -> Result<String, IndexError> {
    if let Some((_, workflow)) = &package.manifests().workflow {
        // A bare Riela digest (no format) is not a v1 digest and is never trusted.
        return workflow
            .integrity
            .as_ref()
            .filter(|integrity| integrity.format.is_some())
            .map(|integrity| integrity.digest.clone())
            .ok_or_else(|| IndexError::DigestMismatch(workflow.name.clone()));
    }
    let plugin = package
        .manifests()
        .plugin
        .as_ref()
        .ok_or_else(|| IndexError::InvalidPublication(directory.to_owned()))?;
    let bad_record = || IndexError::InvalidPublication(plugin.id.clone());
    let key = package_filesystem_key(&plugin.id);
    let record_path = format!("registry/{key}.json");
    let Some(stat) = stat_optional(root, &record_path)? else {
        return Err(bad_record());
    };
    if stat.info.kind != FileKind::Regular {
        return Err(bad_record());
    }
    let raw = root.read_file(&record_path, RECORD_LIMIT)?;
    if stat_optional(root, &record_path)? != Some(stat) {
        return Err(FsafeError::IdentityChanged.into());
    }
    let actual: PublicationRecord = serde_json::from_slice(&raw).map_err(|_| bad_record())?;
    let expected = PublicationRecord::new(&plugin.id, registry, &actual.checksum)?;
    if actual != expected || directory != format!("{}/workflow", expected.source_path) {
        return Err(bad_record());
    }
    Ok(actual.checksum)
}

pub(crate) fn local_packages(root: &Root) -> Result<Vec<IndexPackage>, IndexError> {
    gather_packages(root, |directory, package| {
        package_summary(directory, &package)
    })
}

fn gather_packages(
    registry: &Root,
    mut build: impl FnMut(&str, PackageInspection) -> Result<IndexPackage, IndexError>,
) -> Result<Vec<IndexPackage>, IndexError> {
    let packages = registry.open_dir("packages")?;
    let mut candidates = Vec::new();
    for name in packages.names_at("")? {
        if name.starts_with('.') {
            continue;
        }
        let Some(directory) = open_directory(&packages, &name)? else {
            continue;
        };
        if let Some(relative) = package_relative(&directory, &name)? {
            candidates.push(relative);
        } else if name.starts_with('@') {
            for child in directory.names_at("")? {
                if child.starts_with('.') {
                    continue;
                }
                let Some(root) = open_directory(&directory, &child)? else {
                    continue;
                };
                if let Some(relative) = package_relative(&root, &format!("{name}/{child}"))? {
                    candidates.push(relative);
                }
                if candidates.len() > PACKAGE_LIMIT {
                    return Err(IndexError::TooLarge);
                }
            }
        }
        if candidates.len() > PACKAGE_LIMIT {
            return Err(IndexError::TooLarge);
        }
    }
    let mut result = Vec::with_capacity(candidates.len());
    for relative in candidates {
        let directory = packages.open_dir(&relative)?;
        let manifest = inspect_pinned_package(&directory)?;
        if packages.open_dir(&relative)?.identity() != directory.identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        result.push(build(&format!("packages/{relative}"), manifest)?);
    }
    result.sort_by(|a, b| (&a.name, &a.directory).cmp(&(&b.name, &b.directory)));
    Ok(result)
}

fn open_directory(root: &Root, leaf: &str) -> Result<Option<Root>, IndexError> {
    match stat_optional(root, leaf)?.map(|stat| stat.info.kind) {
        Some(FileKind::Directory) => Ok(Some(root.open_dir(leaf)?)),
        Some(FileKind::Regular) | None => Ok(None),
        Some(_) => Err(IndexError::Invalid(format!(
            "unsafe registry directory {leaf}"
        ))),
    }
}

fn package_relative(root: &Root, relative: &str) -> Result<Option<String>, IndexError> {
    let direct = has_package_markers(root)?;
    let wrapped = open_directory(root, "workflow")?
        .map(|root| has_package_markers(&root))
        .transpose()?
        .unwrap_or(false);
    match (direct, wrapped) {
        (true, true) => Err(IndexError::Invalid(format!(
            "multiple package roots under {relative}"
        ))),
        (true, false) => Ok(Some(relative.to_owned())),
        (false, true) => Ok(Some(format!("{relative}/workflow"))),
        (false, false) => Ok(None),
    }
}

fn has_package_markers(root: &Root) -> Result<bool, FsafeError> {
    Ok(root
        .names_at("")?
        .iter()
        .any(|name| [NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST].contains(&name.as_str())))
}

fn package_summary(
    directory: &str,
    package: &PackageInspection,
) -> Result<IndexPackage, IndexError> {
    if !safe_directory(directory) {
        return Err(IndexError::Invalid(
            "unsafe registry package directory".to_owned(),
        ));
    }
    let manifests = package.manifests();
    let workflow = manifests.workflow.as_ref().map(|(_, manifest)| manifest);
    let plugin = manifests.plugin.as_ref();
    let (name, version) = if let Some(workflow) = workflow {
        (workflow.name.clone(), workflow.version.clone())
    } else if let Some(plugin) = plugin {
        (plugin.id.clone(), Some(plugin.version.clone()))
    } else {
        return Err(IndexError::Invalid("package manifest missing".to_owned()));
    };
    let mut result = IndexPackage {
        name,
        version,
        directory: directory.to_owned(),
        ..IndexPackage::default()
    };
    if let Some(workflow) = workflow {
        let details = workflow
            .workflow
            .as_ref()
            .and_then(|selection| match selection {
                WorkflowSelection::Details(details) => Some(details),
                WorkflowSelection::Path(_) => None,
            });
        result.title = workflow
            .title
            .clone()
            .or_else(|| details.and_then(|detail| detail.title.clone()));
        result.description = workflow
            .description
            .clone()
            .or_else(|| details.map(|detail| detail.description.clone()));
        result.tags = workflow.tags.clone().unwrap_or_default();
        result.backends = workflow.backends.clone().unwrap_or_default();
        let mut backends: BTreeSet<_> = result
            .backends
            .iter()
            .map(|value| value.to_lowercase())
            .collect();
        for selection in workflow
            .workflow
            .iter()
            .chain(workflow.workflows.iter().flatten())
        {
            if let WorkflowSelection::Details(details) = selection {
                for backend in details.backends.iter().flatten() {
                    if backends.insert(backend.to_lowercase()) {
                        result.backends.push(backend.clone());
                    }
                }
            }
        }
        result.workflow = Some(IndexWorkflow {
            directory: workflow.workflow_directory.clone(),
        });
        result.required_environment = workflow
            .environment_variables
            .iter()
            .flatten()
            .filter(|var| match var {
                EnvironmentVariable::Name(_) => true,
                EnvironmentVariable::Details(detail) => detail.required,
            })
            .map(serde_json::to_value)
            .collect::<Result<_, _>>()?;
        result.dependencies = workflow
            .dependencies
            .iter()
            .flatten()
            .map(serde_json::to_value)
            .collect::<Result<_, _>>()?;
        result.checksum = workflow.checksum.clone().map(IndexChecksum::Text);
        result.checksum_algorithm = workflow.checksum_algorithm.clone();
        result.integrity = workflow
            .integrity
            .as_ref()
            .map(serde_json::to_value)
            .transpose()?;
        result.addons = workflow
            .plugins
            .iter()
            .flatten()
            .map(|addon| {
                Ok::<_, serde_json::Error>(IndexPlugin {
                    name: addon.name.clone(),
                    version: Some(addon.version.clone()),
                    source_path: Some(addon.source_path.clone()),
                    content_digest: addon.content_digest.clone(),
                    execution: addon
                        .execution
                        .as_ref()
                        .map(serde_json::to_value)
                        .transpose()?,
                    capabilities: addon
                        .capabilities
                        .iter()
                        .flatten()
                        .map(serde_json::to_value)
                        .collect::<Result<_, _>>()?,
                })
            })
            .collect::<Result<_, _>>()?;
    }
    if let Some(plugin) = plugin {
        if result.title.is_none() {
            result.title = Some(plugin.name.clone());
        }
        if result.description.is_none() {
            result.description = plugin.description.clone();
        }
        result.plugins.push(IndexPlugin {
            name: plugin.id.clone(),
            version: Some(plugin.version.clone()),
            source_path: None,
            content_digest: None,
            execution: Some(serde_json::json!({"kind":"declarative"})),
            capabilities: Vec::new(),
        });
    }
    if result.version.is_some() {
        match package.registry_view(None) {
            Ok(view) => {
                result.kind = match view.kind {
                    PackageKind::Workflow => IndexKind::Workflow,
                    PackageKind::Combined => IndexKind::Combined,
                    PackageKind::Plugin => IndexKind::Plugin,
                };
                result.workflow_ids = view
                    .workflows
                    .into_iter()
                    .map(|workflow| workflow.id)
                    .collect();
            }
            Err(ManifestError::UnsupportedNativeBundle) => result.kind = IndexKind::Plugin,
            Err(error) => return Err(error.into()),
        }
    }
    Ok(result)
}

fn release_archive_name(name: &str, version: &str) -> Result<String, IndexError> {
    if !valid_package_name(name)
        || !noko_fsafe::valid_component(version.as_bytes())
        || version.contains(['\\', ':'])
        || version.chars().any(char::is_control)
    {
        return Err(IndexError::Invalid(
            "invalid release package or version".to_owned(),
        ));
    }
    Ok(format!(
        "{}-{}.nokopkg",
        package_filesystem_key(name),
        package_filesystem_key(version)
    ))
}

/// Build a release URL with its asset key percent-encoded exactly once.
pub fn release_archive_url(
    registry_url: &str,
    name: &str,
    version: &str,
) -> Result<Url, IndexError> {
    let (owner, repo) = github_repository(registry_url)
        .ok_or_else(|| IndexError::Invalid("invalid release registry URL".to_owned()))?;
    let asset = release_archive_name(name, version)?;
    let mut url = Url::parse("https://github.com/").expect("valid fixed release origin");
    url.path_segments_mut()
        .expect("hierarchical release URL")
        .pop_if_empty()
        .extend([owner, repo, "releases", "download", version]);
    // The asset is already a wire-encoded key. Adding it as an unencoded
    // path segment would encode its percent signs a second time.
    let path = format!("{}/{asset}", url.path());
    url.set_path(&path);
    Ok(url)
}

#[cfg(unix)]
fn release_archive_digest(
    root: &Root,
    version: &str,
    asset: &str,
) -> Result<Option<String>, IndexError> {
    use crate::checked_file::CheckedFile;
    use ring::digest::{Context, SHA256};
    use std::{fmt::Write, io::Read};
    const LIMIT: u64 = crate::archive::MAX_EXPANDED_BYTES + 1024 * 1024 * 1024;
    let relative = format!("releases/download/{version}");
    let full_path = format!("{relative}/{asset}");
    let Some(stat) = stat_optional(root, &full_path)? else {
        return Ok(None);
    };
    if stat.info.kind != FileKind::Regular || stat.info.size > LIMIT {
        return Err(IndexError::Invalid(format!(
            "unsafe or oversized release archive {asset}"
        )));
    }
    let directory = root.open_dir(&relative)?;
    let mut file = CheckedFile::open(&directory, asset, stat)?;
    let mut remaining = file.size();
    let mut digest = Context::new(&SHA256);
    let mut chunk = [0; 32 * 1024];
    while remaining > 0 {
        let count = remaining.min(chunk.len() as u64) as usize;
        file.file.read_exact(&mut chunk[..count])?;
        digest.update(&chunk[..count]);
        remaining -= count as u64;
    }
    file.verify(&directory, asset)?;
    if root.stat_at(&full_path)? != stat {
        return Err(FsafeError::IdentityChanged.into());
    }
    let mut hex = String::from("sha256:");
    for byte in digest.finish().as_ref() {
        write!(&mut hex, "{byte:02x}").expect("writing to String cannot fail");
    }
    Ok(Some(hex))
}

#[cfg(not(unix))]
fn release_archive_digest(_: &Root, _: &str, _: &str) -> Result<Option<String>, IndexError> {
    Err(FsafeError::Unsupported.into())
}

/// Whether to atomically publish, preview, or check current canonical bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IndexMode {
    Write,
    DryRun,
    Check,
}

#[derive(Debug, Clone, PartialEq)]
pub struct IndexUpdate {
    pub index: RegistryIndex,
    pub up_to_date: bool,
}

/// Verify every package, compare canonical bytes, and publish only in Write mode.
pub fn update_index(
    registry_root: &Path,
    registry_id: &str,
    registry_url: Option<&str>,
    mode: IndexMode,
) -> Result<IndexUpdate, IndexError> {
    let pinned = PinnedRoot::open_from_slash(registry_root, false, None)?;
    let root = pinned.root();
    let index = generate_pinned(root, registry_id, registry_url)?;
    let bytes = canonical_index_bytes(serde_json::to_value(&index)?)?;
    if bytes.len() as u64 > INDEX_LIMIT {
        return Err(IndexError::TooLarge);
    }
    let old = stat_optional(root, INDEX_NAME)?
        .map(|stat| {
            if stat.info.kind != FileKind::Regular {
                return Err(IndexError::Invalid(
                    "registry index is not a regular file".to_owned(),
                ));
            }
            Ok(root.read_file(INDEX_NAME, INDEX_LIMIT)?)
        })
        .transpose()?;
    let up_to_date = old.as_deref() == Some(bytes.as_slice());
    if mode == IndexMode::Check && !up_to_date {
        return Err(IndexError::Stale);
    }
    pinned.require_configured_path_identity()?;
    if mode == IndexMode::Write && !up_to_date {
        root.write_atomic(INDEX_NAME, &bytes, 0o644)?;
        pinned.require_configured_path_identity()?;
    }
    Ok(IndexUpdate { index, up_to_date })
}

fn canonical_index_bytes(mut value: Value) -> Result<Vec<u8>, serde_json::Error> {
    value.sort_all_objects();
    let mut bytes = serde_json::to_vec_pretty(&value)?;
    bytes.push(b'\n');
    Ok(bytes)
}

#[cfg(test)]
mod canonical_index_tests {
    #[test]
    fn sorts_nested_objects_and_retains_newline() {
        let value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::canonical_index_bytes(value).unwrap(),
            b"{\n  \"a\": 0,\n  \"z\": {\n    \"a\": 2,\n    \"z\": 1\n  }\n}\n"
        );
    }
}
