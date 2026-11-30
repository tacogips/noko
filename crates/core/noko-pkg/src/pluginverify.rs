//! Verify installed plugin dependencies against the independent package lock.

use crate::{
    installed::{InstalledError, InstalledReader},
    integrity::PackageInspection,
    lockfile::LockEntry,
    manifest::{MANIFEST_LIMIT, ManifestError, PLUGIN_MANIFEST, valid_package_name},
    plugin_manifest::{PluginManifest, is_shipped_executable_name},
};
use noko_fsafe::{FileKind, FsafeError, Root};
use noko_registry::{PluginActionBinding, catalog::PluginScope};
use std::path::{Path, PathBuf};

/// An exact plugin dependency from the consuming workflow or its resolver.
pub struct ExpectedPluginDependency<'a> {
    pub package_name: &'a str,
    pub package_version: &'a str,
    pub registry_id: Option<&'a str>,
    pub plugin_id: &'a str,
    pub plugin_version: &'a str,
    pub workflow_id: &'a str,
    pub action_name: &'a str,
    pub pinned_executable: &'a Path,
    pub manifest_digest: Option<[u8; 32]>,
}

/// The independently locked installation available at a catalog rank.
#[derive(Clone, Copy)]
pub struct PluginStore<'a> {
    pub scope: PluginScope,
    pub reader: &'a InstalledReader,
}

/// Verified action with its executable classified for the consumer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedPluginDependency {
    pub scope: PluginScope,
    pub package_digest: String,
    pub manifest_digest: [u8; 32],
    pub binding: PluginActionBinding,
    pub executable: PluginExecutable,
}

/// Shipped names must be looked up by the host in its trusted binary catalog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PluginExecutable {
    PackageRelative(PathBuf),
    Shipped(String),
}

#[derive(Debug, thiserror::Error)]
pub enum PluginVerifyError {
    #[error("invalid installed plugin dependency request")]
    InvalidExpectation,
    #[error("installed plugin dependency not found: {0}")]
    NotFound(String),
    #[error("ambiguous installed plugin stores at scope {0:?}")]
    AmbiguousStore(PluginScope),
    #[error("ambiguous plugin action binding for {0}")]
    AmbiguousBinding(String),
    #[error("installed plugin package digest mismatch: {0}")]
    DigestMismatch(String),
    #[error("installed plugin package or version mismatch: {0}")]
    IdentityMismatch(String),
    #[error("installed plugin manifest differs from its verified binding")]
    ManifestMismatch,
    #[error("installed plugin action or executable mismatch for {0}")]
    BindingMismatch(String),
    #[error(transparent)]
    Installed(#[from] InstalledError),
    #[error(transparent)]
    Manifest(#[from] ManifestError),
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
}

/// Verify the highest present installation and keep its shared lock through
/// the visitor's access to its pinned package root. Only confirmed absence
/// permits consulting the next scope. The caller may configure one store per
/// scope and must use the host's trusted binary catalog for shipped executables.
pub fn with_verified_plugin_dependency<T>(
    stores: &[PluginStore<'_>],
    expected: &ExpectedPluginDependency<'_>,
    visit: impl FnOnce(&Root, &VerifiedPluginDependency) -> Result<T, PluginVerifyError>,
) -> Result<T, PluginVerifyError> {
    if !valid_package_name(expected.package_name)
        || [
            expected.package_version,
            expected.plugin_id,
            expected.plugin_version,
            expected.workflow_id,
            expected.action_name,
        ]
        .iter()
        .any(|field| field.is_empty() || field.chars().any(char::is_control))
        || expected.pinned_executable.as_os_str().is_empty()
    {
        return Err(PluginVerifyError::InvalidExpectation);
    }
    let mut visit = Some(visit);
    for scope in [
        PluginScope::Project,
        PluginScope::User,
        PluginScope::EmbeddedOfficial,
    ] {
        let mut candidates = stores.iter().filter(|store| store.scope == scope);
        let Some(store) = candidates.next() else {
            continue;
        };
        if candidates.next().is_some() {
            return Err(PluginVerifyError::AmbiguousStore(scope));
        }
        let result = store
            .reader
            .with_plugin_package(expected.package_name, |root, entry, inspection| {
                let verified = verify_package(root, entry, inspection, expected, scope)?;
                let value = visit
                    .take()
                    .expect("a successful admission visits exactly once")(
                    root, &verified
                )?;
                if manifest_hash(&manifest_bytes(root)?) != verified.manifest_digest {
                    return Err(PluginVerifyError::ManifestMismatch);
                }
                Ok(value)
            })
            .map_err(|error| match error {
                PluginVerifyError::Installed(InstalledError::DigestMismatch) => {
                    PluginVerifyError::DigestMismatch(expected.package_name.to_owned())
                }
                other => other,
            })?;
        if let Some(verified) = result {
            return Ok(verified);
        }
    }
    Err(PluginVerifyError::NotFound(
        expected.package_name.to_owned(),
    ))
}

fn verify_package(
    root: &Root,
    entry: &LockEntry,
    inspection: &PackageInspection,
    expected: &ExpectedPluginDependency<'_>,
    scope: PluginScope,
) -> Result<VerifiedPluginDependency, PluginVerifyError> {
    let check_identity = || PluginVerifyError::IdentityMismatch(expected.package_name.to_owned());
    let check_binding = || PluginVerifyError::BindingMismatch(expected.workflow_id.to_owned());
    if let Some((_, workflow)) = &inspection.manifests().workflow {
        workflow.require_execution_supported()?;
    }
    if entry.name != expected.package_name
        || entry.version.as_deref() != Some(expected.package_version)
        || expected
            .registry_id
            .is_some_and(|registry| entry.registry.as_deref() != Some(registry))
    {
        return Err(check_identity());
    }
    // The installed reader has verified this exact entry against the framed
    // package digest and its action payloads under the persistent store lock.
    let plugin = inspection
        .manifests()
        .plugin
        .as_ref()
        .ok_or_else(check_identity)?;
    if plugin.id != expected.plugin_id || plugin.version != expected.plugin_version {
        return Err(check_identity());
    }

    let mut actions = plugin
        .action_bindings()
        .map_err(|_| PluginVerifyError::ManifestMismatch)?
        .into_iter()
        .filter(|binding| {
            binding
                .workflow_ids
                .iter()
                .any(|id| id == expected.workflow_id)
        });
    let binding = actions.next().ok_or_else(check_binding)?;
    if actions.next().is_some() {
        return Err(PluginVerifyError::AmbiguousBinding(
            expected.workflow_id.to_owned(),
        ));
    }
    if binding.plugin_id != expected.plugin_id
        || binding.action_name != expected.action_name
        || binding.pinned_executable.as_os_str() != expected.pinned_executable.as_os_str()
    {
        return Err(check_binding());
    }

    let bytes = manifest_bytes(root)?;
    let text = std::str::from_utf8(&bytes).map_err(|_| PluginVerifyError::ManifestMismatch)?;
    let actual = PluginManifest::decode(text).map_err(ManifestError::from)?;
    if &actual != plugin {
        return Err(PluginVerifyError::ManifestMismatch);
    }
    let manifest_digest = manifest_hash(&bytes);
    if expected
        .manifest_digest
        .is_some_and(|digest| digest != manifest_digest)
    {
        return Err(PluginVerifyError::ManifestMismatch);
    }

    let executable = binding
        .pinned_executable
        .to_str()
        .ok_or_else(check_binding)?;
    let executable = if is_shipped_executable_name(executable) {
        PluginExecutable::Shipped(executable.to_owned())
    } else {
        PluginExecutable::PackageRelative(binding.pinned_executable.clone())
    };
    Ok(VerifiedPluginDependency {
        scope,
        package_digest: inspection.digest().to_owned(),
        manifest_digest,
        binding,
        executable,
    })
}

fn manifest_bytes(root: &Root) -> Result<Vec<u8>, PluginVerifyError> {
    let expected = root.stat_at(PLUGIN_MANIFEST)?;
    if expected.info.kind != FileKind::Regular
        || expected.info.nlink != 1
        || expected.info.mode & 0o022 != 0
        || expected.info.size > MANIFEST_LIMIT
    {
        return Err(PluginVerifyError::ManifestMismatch);
    }
    let bytes = root.read_file(PLUGIN_MANIFEST, MANIFEST_LIMIT)?;
    if bytes.len() as u64 != expected.info.size || root.stat_at(PLUGIN_MANIFEST)? != expected {
        return Err(PluginVerifyError::ManifestMismatch);
    }
    Ok(bytes)
}

fn manifest_hash(bytes: &[u8]) -> [u8; 32] {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .try_into()
        .expect("SHA-256 has a fixed 32-byte digest")
}
