//! Immutable installed copies and recoverable registry publication.

mod journal;
mod purge;

use std::path::Path;

use chrono::{DateTime, TimeDelta, Utc};
use noko_fsafe::{Container, FileKind, FsafeError, Root, SyncMode};
use url::Url;

use crate::{
    manifest::{BuildHook, Executable, PluginId, PluginManifest},
    registry::{ManifestDigest, PluginRecord, PluginSource, RegistryError, RegistrySnapshot},
};

use super::{LifecycleError, ManifestHeader, PluginLifecycle, UninstallOutcome};
use journal::{Change, Inode, Journal, PREFIX, STAGE, identity_at, open_installed};

type StagedDigestResult = (
    Inode,
    ManifestDigest,
    std::collections::BTreeMap<std::path::PathBuf, ManifestDigest>,
);

/// Reports that the supervised build did not complete successfully.
#[derive(Debug)]
pub enum BuildHookFailure {
    /// The build did not complete successfully.
    Failed,
    /// The build encountered a registry access failure.
    Registry(RegistryError),
}

/// An admitted build step inside the exact private install staging directory.
pub struct StagedPluginBuild<'a> {
    container: &'a Container,
    header: &'a ManifestHeader,
    index: usize,
    hook: &'a BuildHook,
    registry: &'a RegistrySnapshot,
}

impl StagedPluginBuild<'_> {
    pub fn path(&self) -> &Path {
        self.header.root.path()
    }

    pub fn manifest(&self) -> &PluginManifest {
        &self.header.manifest
    }

    /// Registry state captured under the transaction lock before this build.
    pub fn registry_snapshot(&self) -> &RegistrySnapshot {
        self.registry
    }

    pub fn hook(&self) -> &BuildHook {
        self.hook
    }

    pub fn index(&self) -> usize {
        self.index
    }

    pub(crate) fn require_current(&self) -> Result<(), LifecycleError> {
        self.container.require_identity()?;
        let root = self.container.root().open_dir(STAGE)?;
        if root.identity() != self.header.root.root().identity()
            || ManifestDigest::of(&self.header.pin.read_manifest()?) != self.header.digest
        {
            return Err(LifecycleError::RegistrationChanged);
        }
        Ok(())
    }

    pub(crate) fn pin_build_file(
        &self,
        executable: &Executable,
    ) -> Result<super::PinnedExecutable, LifecycleError> {
        self.require_current()?;
        self.header
            .root
            .pin(executable.as_str(), true)
            .map(super::PinnedExecutable)
    }
}

/// The host's confined supervisor for install and update hooks.
pub trait ConfinedBuildRunner {
    /// Run one declared hook inside the supplied staging root and wait for its full termination.
    ///
    /// Implementations must use the plugin sandbox, respect the hook timeout, and
    /// refuse unavailable confinement before starting a process.
    fn run_confined(&self, staging_root: &Path, hook: &BuildHook) -> Result<(), BuildHookFailure>;

    /// Receive the capability for the exact staging directory created by the installer.
    /// Use its registry snapshot instead of reopening the transaction-locked store.
    fn run_staged(&self, stage: StagedPluginBuild<'_>) -> Result<(), BuildHookFailure> {
        self.run_confined(stage.path(), stage.hook())
    }
}

/// A catalog archive's verified source and manifest digest.
pub struct CatalogInstall<'a> {
    pub source_uri: &'a Url,
    pub expected_manifest_digest: ManifestDigest,
}

/// Owner options for install and update. Without a supervisor, declared builds fail closed.
#[derive(Default)]
pub struct InstallOptions<'a> {
    pub no_build: bool,
    pub build_runner: Option<&'a dyn ConfinedBuildRunner>,
}

impl PluginLifecycle<'_> {
    /// Install an immutable copy of an admitted local plugin.
    pub fn install_local(
        &self,
        source: &Path,
        when: DateTime<Utc>,
        options: InstallOptions<'_>,
    ) -> Result<PluginRecord, LifecycleError> {
        self.replace_local(source, None, when, options, None)
    }

    /// Install a verified, prebuilt catalog release.
    pub fn install_catalog(
        &self,
        source: &Path,
        release: CatalogInstall<'_>,
        when: DateTime<Utc>,
    ) -> Result<PluginRecord, LifecycleError> {
        if release.source_uri.scheme() != "https" {
            return Err(LifecycleError::InvalidSource);
        }
        let record = self.replace_local(
            source,
            None,
            when,
            InstallOptions {
                no_build: true,
                build_runner: None,
            },
            Some(release),
        )?;
        self.store.clear_auto_install_suppression(record.id())?;
        Ok(record)
    }

    /// Update an installed copy from an admitted local source, preserving enabled state and data.
    pub fn update_local(
        &self,
        id: &PluginId,
        source: &Path,
        when: DateTime<Utc>,
        options: InstallOptions<'_>,
    ) -> Result<PluginRecord, LifecycleError> {
        self.migrate_legacy(id)?;
        self.replace_local(source, Some(id), when, options, None)
    }

    /// Uninstall an installed plugin while retaining its config, state, and logs.
    pub fn uninstall(&self, id: &PluginId) -> Result<PluginRecord, LifecycleError> {
        let outcome = self.uninstall_with_outcome(id)?;
        if let Some(warning) = &outcome.suppression_warning {
            eprintln!("{warning}");
        }
        Ok(outcome.record)
    }

    /// Uninstall and report any post-commit suppression warning.
    pub fn uninstall_with_outcome(
        &self,
        id: &PluginId,
    ) -> Result<UninstallOutcome, LifecycleError> {
        self.remove_installed(id, false)
    }

    /// Uninstall an installed plugin and remove its existing configuration and state.
    pub fn uninstall_and_purge(&self, id: &PluginId) -> Result<PluginRecord, LifecycleError> {
        let outcome = self.uninstall_and_purge_with_outcome(id)?;
        if let Some(warning) = &outcome.suppression_warning {
            eprintln!("{warning}");
        }
        Ok(outcome.record)
    }

    /// Uninstall and purge, reporting any post-commit suppression warning.
    pub fn uninstall_and_purge_with_outcome(
        &self,
        id: &PluginId,
    ) -> Result<UninstallOutcome, LifecycleError> {
        self.remove_installed(id, true)
    }

    fn remove_installed(
        &self,
        id: &PluginId,
        purge: bool,
    ) -> Result<UninstallOutcome, LifecycleError> {
        let result = self.store.update_installed_and_finalize(
            |scope, snapshot| {
                let installed = open_installed(scope)?;
                journal::recover(scope, &installed, snapshot, self.store.path())?;
                let before = snapshot.get(id).ok_or(LifecycleError::NotRegistered)?;
                if before.source_kind() != PluginSource::Installed {
                    return Err(LifecycleError::WrongSourceKind);
                }
                let live = self.verify_installed(before, &installed)?;
                let purge = purge
                    .then(|| purge::Purge::capture(scope, id))
                    .transpose()?;
                let (_container, mut operation) =
                    start(scope, &installed, id, Some(before.clone()), Some(live))?;
                operation.change = Change::Ready {
                    after: None,
                    stage: None,
                };
                operation.purge = purge;
                operation.write(scope)?;
                operation.publish(scope, &installed)?;
                snapshot.remove(id).ok_or(LifecycleError::NotRegistered)
            },
            |scope, snapshot| self.finalize_installed(scope, snapshot),
        );
        let record = self.complete(result)?;
        let suppression_warning = if record.source_uri().scheme() == "https" {
            self.store.suppress_auto_install(id).err().map(|error| {
                format!("warning: plugin {id} was uninstalled but auto-install suppression could not be recorded: {error}")
            })
        } else {
            None
        };
        Ok(UninstallOutcome {
            record,
            suppression_warning,
        })
    }

    /// Repair an interrupted installed operation under the persistent registry lock.
    pub fn recover_installed(&self) -> Result<(), LifecycleError> {
        self.store.update_installed(|scope, snapshot| {
            let installed = open_installed(scope)?;
            journal::recover(scope, &installed, snapshot, self.store.path())
        })
    }

    fn replace_local(
        &self,
        source: &Path,
        update_id: Option<&PluginId>,
        when: DateTime<Utc>,
        options: InstallOptions<'_>,
        catalog: Option<CatalogInstall<'_>>,
    ) -> Result<PluginRecord, LifecycleError> {
        self.recover_installed()?;
        if source.starts_with(self.store.path()) || self.store.path().starts_with(source) {
            return Err(LifecycleError::OverlappingStorage);
        }
        let header = self.admission.manifest_header(source)?;
        header
            .manifest
            .validate_for(self.admission.platform, &self.admission.version)?;
        let id = header.manifest.id();
        if let Some(release) = &catalog {
            if self.store.read()?.get(id).is_some() {
                return Err(LifecycleError::AlreadyRegistered);
            }
            if !header.manifest.build().is_empty() {
                return Err(LifecycleError::InvalidSource);
            }
            if header.digest != release.expected_manifest_digest {
                return Err(LifecycleError::RegistrationChanged);
            }
        }
        if update_id.is_some_and(|expected| expected != id) {
            return Err(LifecycleError::RegistrationChanged);
        }
        if !options.no_build
            && !header.manifest.build().is_empty()
            && options.build_runner.is_none()
        {
            return Err(LifecycleError::BuildSupervisorRequired);
        }
        self.replace_admitted(
            &header,
            update_id,
            when,
            options,
            catalog.map(|release| release.source_uri),
        )
    }

    fn replace_admitted(
        &self,
        header: &ManifestHeader,
        update_id: Option<&PluginId>,
        when: DateTime<Utc>,
        options: InstallOptions<'_>,
        catalog_uri: Option<&Url>,
    ) -> Result<PluginRecord, LifecycleError> {
        let id = header.manifest.id();
        let source_uri = match catalog_uri {
            Some(uri) => uri.clone(),
            None => Url::from_file_path(header.root.path())
                .map_err(|_| LifecycleError::InvalidSource)?,
        };

        let result = self.store.update_installed_and_finalize(
            |scope, snapshot| {
                let installed = open_installed(scope)?;
                journal::recover(scope, &installed, snapshot, self.store.path())?;
                let before = match (update_id, snapshot.get(id)) {
                    (None, None) => None,
                    (None, Some(_)) => return Err(LifecycleError::AlreadyRegistered),
                    (Some(_), None) => return Err(LifecycleError::NotRegistered),
                    (Some(_), Some(record)) if record.source_kind() != PluginSource::Installed => {
                        return Err(LifecycleError::WrongSourceKind);
                    }
                    (Some(_), Some(record)) => Some(record.clone()),
                };
                let live = before
                    .as_ref()
                    .map(|record| self.verify_installed(record, &installed))
                    .transpose()?;
                if identity_at(&installed, id.as_str())? != live {
                    return Err(LifecycleError::AmbiguousInstalledTransaction);
                }

                let mut replacement = match &before {
                    Some(record) => {
                        let mut replacement = record.clone();
                        let when = if when == record.updated_at() {
                            when.checked_add_signed(TimeDelta::nanoseconds(1))
                                .ok_or(RegistryError::InvalidRecord)?
                        } else {
                            when
                        };
                        replacement.refresh_installed(source_uri, header.digest, when)?;
                        replacement
                    }
                    None => PluginRecord::installed(
                        id.clone(),
                        self.store.path(),
                        source_uri,
                        when,
                        header.digest,
                    )?,
                };
                self.store.prepare_data_dirs_locked(id)?;
                let (container, mut operation) =
                    start(scope, &installed, id, before.clone(), live)?;
                let (staged, digest, binary_digests) = self.stage(
                    header,
                    &container,
                    options,
                    replacement.root_path(),
                    snapshot,
                )?;
                // Keep the old published tree and trust on digest drift. The journal is
                // still in its preparing state, so recovery discards this staged tree.
                if before.as_ref().is_some_and(|record| {
                    record
                        .trust_tier()
                        .is_some_and(|tier| tier > super::PluginTrustTier::Read)
                        && !record.matches_binary_digests(&binary_digests)
                }) {
                    return Err(LifecycleError::ApprovedExecutableChanged);
                }
                replacement.set_binary_policy(
                    before
                        .as_ref()
                        .and_then(|record| record.trust_tier())
                        .unwrap_or(super::PluginTrustTier::Read),
                    binary_digests,
                );
                if digest != replacement.manifest_digest() {
                    return Err(LifecycleError::RegistrationChanged);
                }
                operation.change = Change::Ready {
                    after: Some(Box::new(replacement.clone())),
                    stage: Some(staged),
                };
                operation.write(scope)?;
                operation.publish(scope, &installed)?;

                if let Some(record) = snapshot.get_mut(id) {
                    std::mem::swap(record, &mut replacement);
                    Ok(record.clone())
                } else {
                    snapshot.insert(replacement.clone())?;
                    Ok(replacement)
                }
            },
            |scope, snapshot| self.finalize_installed(scope, snapshot),
        );
        self.complete(result)
    }

    fn stage(
        &self,
        source: &ManifestHeader,
        container: &Container,
        options: InstallOptions<'_>,
        final_root: &Path,
        registry: &RegistrySnapshot,
    ) -> Result<StagedDigestResult, LifecycleError> {
        container.require_identity()?;
        source.root.require_current()?;
        let source_root = source.root.root();
        let inventory = observe_source(source_root)?;
        source_root.copy_tree("", container.root(), STAGE)?;
        if observe_source(source_root)? != inventory
            || ManifestDigest::of(&source.pin.read_manifest()?) != source.digest
        {
            return Err(LifecycleError::RegistrationChanged);
        }
        source.root.require_current()?;
        let path = container.path().join(STAGE);
        let stage = container.root().open_dir(STAGE)?;
        if !options.no_build && !source.manifest.build().is_empty() {
            make_build_root_private(&stage)?;
        }
        let staged_manifest = self.admission.manifest_header(&path)?;
        if staged_manifest.digest != source.digest {
            return Err(LifecycleError::RegistrationChanged);
        }
        if !options.no_build {
            for (index, hook) in staged_manifest.manifest.build().iter().enumerate() {
                options
                    .build_runner
                    .ok_or(LifecycleError::BuildSupervisorRequired)?
                    .run_staged(StagedPluginBuild {
                        container,
                        header: &staged_manifest,
                        index,
                        hook,
                        registry,
                    })
                    .map_err(|error| match error {
                        BuildHookFailure::Failed => LifecycleError::BuildFailed,
                        BuildHookFailure::Registry(error) => LifecycleError::Registry(error),
                    })?;
                if ManifestDigest::of(&staged_manifest.pin.read_manifest()?) != source.digest {
                    return Err(LifecycleError::RegistrationChanged);
                }
            }
        }
        container.require_identity()?;
        if container.root().open_dir(STAGE)?.identity() != stage.identity() {
            return Err(LifecycleError::RegistrationChanged);
        }
        // A build may have added a hard link. Never chmod a shared inode.
        let _ = observe_source(&stage)?;
        // Seal first so the final admission captures the file modes that will be published.
        stage.seal_execution_readonly("")?;
        stage.sync_tree("", SyncMode::FullBarrier)?;
        container.root().sync_dir(SyncMode::FullBarrier)?;
        let admitted = self.admission.admit(&path)?;
        Ok((
            stage.identity().into(),
            admitted.manifest_digest(),
            admitted.binary_digests(final_root)?,
        ))
    }

    fn verify_installed(
        &self,
        record: &PluginRecord,
        installed: &Root,
    ) -> Result<Inode, LifecycleError> {
        let path = self.store.paths(record.id()).installed;
        if path != record.root_path() {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        let tree = installed.open_dir(record.id().as_str())?;
        let header = self.admission.manifest_header(&path)?;
        if header.root.root().identity() != tree.identity()
            || header.manifest.id() != record.id()
            || header.digest != record.manifest_digest()
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        let metadata = tree.stat_at("")?.info;
        if metadata.mode & 0o7777 != 0o500
            || tree
                .inventory()?
                .iter()
                .any(|entry| entry.info.mode & 0o7222 != 0)
        {
            return Err(LifecycleError::AmbiguousInstalledTransaction);
        }
        Ok(tree.identity().into())
    }

    fn finalize_installed(
        &self,
        scope: &Root,
        snapshot: &RegistrySnapshot,
    ) -> Result<(), LifecycleError> {
        let installed = open_installed(scope)
            .map_err(|error| LifecycleError::InstalledRecoveryRequired(Box::new(error)))?;
        journal::recover(scope, &installed, snapshot, self.store.path())
            .map_err(|error| LifecycleError::InstalledRecoveryRequired(Box::new(error)))
    }

    fn complete<T>(&self, operation: Result<T, LifecycleError>) -> Result<T, LifecycleError> {
        if matches!(
            operation,
            Err(LifecycleError::Registry(
                RegistryError::PublicationUncertain(_)
            ))
        ) {
            return operation;
        }
        self.recover_installed()
            .map_err(|error| LifecycleError::InstalledRecoveryRequired(Box::new(error)))?;
        operation
    }
}

fn start(
    scope: &Root,
    installed: &Root,
    id: &PluginId,
    before: Option<PluginRecord>,
    live_before: Option<Inode>,
) -> Result<(Container, Journal), LifecycleError> {
    let container = Container::create(&installed.stable_path()?, PREFIX)?;
    let directory = container
        .path()
        .file_name()
        .and_then(|value| value.to_str())
        .ok_or(LifecycleError::AmbiguousInstalledTransaction)?
        .to_owned();
    let inode = container.root().identity().into();
    let operation = Journal {
        id: id.clone(),
        directory,
        installed: installed.identity().into(),
        container: inode,
        before,
        live_before,
        change: Change::Preparing,
        purge: None,
    };
    if identity_at(installed, &operation.directory)? != Some(inode) {
        return Err(LifecycleError::AmbiguousInstalledTransaction);
    }
    let persist = || -> Result<(), LifecycleError> {
        installed.sync_dir(SyncMode::FullBarrier)?;
        operation.write(scope)
    };
    if let Err(error) = persist() {
        // Nothing was published. An absent marker rules out an uncertain
        // write, so the still-empty same-process container can be retired.
        if matches!(
            scope.stat_at(crate::registry::INSTALLED_JOURNAL),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound
        ) {
            container.destroy()?;
            installed.sync_dir(SyncMode::FullBarrier)?;
        }
        return Err(error);
    }
    Ok((container, operation))
}

#[cfg(unix)]
fn make_build_root_private(stage: &Root) -> Result<(), LifecycleError> {
    use std::os::unix::fs::PermissionsExt;

    let info = stage.stat_at("")?.info;
    if info.uid != noko_fsafe::current_euid() {
        return Err(LifecycleError::InvalidSource);
    }
    super::pin::open_directory_fd(stage)?
        .set_permissions(std::fs::Permissions::from_mode(0o700))
        .map_err(|source| FsafeError::Io {
            op: "make plugin build staging private",
            path: String::new(),
            source,
        })?;
    Ok(())
}

#[cfg(not(unix))]
fn make_build_root_private(_stage: &Root) -> Result<(), LifecycleError> {
    Err(FsafeError::Unsupported.into())
}

fn observe_source(root: &Root) -> Result<Vec<(String, noko_fsafe::StatInfo)>, LifecycleError> {
    root.inventory()?
        .into_iter()
        .map(|entry| {
            let stat = root.stat_at(&entry.path)?;
            if stat.info != entry.info
                || stat.info.kind == FileKind::Regular && stat.info.nlink != 1
            {
                return Err(FsafeError::IdentityChanged.into());
            }
            Ok((entry.path, stat))
        })
        .collect()
}

#[cfg(all(test, unix))]
mod tests;
