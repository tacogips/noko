//! Admission and owner operations for plugin registrations.

mod installed;
mod pin;

pub use installed::{
    BuildHookFailure, CatalogInstall, ConfinedBuildRunner, InstallOptions, StagedPluginBuild,
};

use std::{collections::BTreeMap, path::Path, sync::Arc};

use chrono::{DateTime, Utc};
use noko_fsafe::FsafeError;
use semver::Version;
use thiserror::Error;

use crate::{
    manifest::{Executable, MANIFEST_FILE, ManifestError, Platform, PluginId, PluginManifest},
    registry::{
        ManifestDigest, PluginRecord, PluginSource, PluginStore, PluginTrustTier, RegistryError,
    },
};
use pin::{PinnedDirectory, PinnedFile};

/// Maximum admitted manifest size, matching the package manifest reader.
pub const MAX_PLUGIN_MANIFEST_BYTES: u64 = 16 * 1024 * 1024;

/// A failure while admitting or managing a plugin.
#[derive(Debug, Error)]
#[non_exhaustive]
pub enum LifecycleError {
    #[error("plugin filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Manifest(#[from] ManifestError),
    #[error(transparent)]
    Registry(#[from] RegistryError),
    #[error("plugin manifest is not UTF-8")]
    InvalidManifestEncoding,
    #[error("plugin file or directory is not eligible for admission")]
    InvalidSource,
    #[error("no approved binary directory is configured")]
    MissingBinaryDirectory,
    #[error("plugin source overlaps private plugin storage")]
    OverlappingStorage,
    #[error("plugin is already registered")]
    AlreadyRegistered,
    #[error("plugin is not registered")]
    NotRegistered,
    #[error("plugin is disabled")]
    Disabled,
    #[error("plugin source kind does not support this operation")]
    WrongSourceKind,
    #[error("installed plugin recovery found an unexpected filesystem state")]
    AmbiguousInstalledTransaction,
    #[error("installed plugin recovery is still required")]
    InstalledRecoveryRequired(#[source] Box<LifecycleError>),
    #[error("plugin build requires a configured confinement supervisor")]
    BuildSupervisorRequired,
    #[error("plugin build failed")]
    BuildFailed,
    #[error("staged plugin executables differ from the approved write-trusted executables")]
    ApprovedExecutableChanged,
    #[error("plugin manifest or registration changed")]
    RegistrationChanged,
}

/// A regular executable pinned to an approved directory and file descriptor.
pub struct PinnedExecutable(PinnedFile);

impl PinnedExecutable {
    pub(crate) fn identity(&self) -> noko_fsafe::Identity {
        self.0.identity()
    }

    pub(crate) fn binary_digest(&self) -> Result<ManifestDigest, LifecycleError> {
        Ok(ManifestDigest::of(&self.0.read_binary()?))
    }

    /// The admitted path, usable only while its identity is verified at handoff.
    pub fn path(&self) -> &Path {
        self.0.path()
    }

    /// Confirm that the approved path still names the admitted executable.
    pub fn require_current(&self) -> Result<(), LifecycleError> {
        self.0.require_current()
    }
}

/// A pinned source with its admitted manifest and runtime entrypoints.
pub struct AdmittedPlugin {
    root: Arc<PinnedDirectory>,
    pin: PinnedFile,
    manifest: PluginManifest,
    digest: ManifestDigest,
    actions: BTreeMap<String, PinnedExecutable>,
    commands: BTreeMap<String, PinnedExecutable>,
    events: BTreeMap<String, PinnedExecutable>,
    startup: BTreeMap<String, PinnedExecutable>,
}

impl AdmittedPlugin {
    /// The admitted source directory.
    pub fn root_path(&self) -> &Path {
        self.root.path()
    }

    /// The parsed manifest associated with the pinned source.
    pub fn manifest(&self) -> &PluginManifest {
        &self.manifest
    }

    /// SHA-256 of the manifest bytes parsed during admission.
    pub fn manifest_digest(&self) -> ManifestDigest {
        self.digest
    }

    /// The pinned executable for a declared action.
    pub fn action(&self, name: &str) -> Option<&PinnedExecutable> {
        self.actions.get(name)
    }

    /// The pinned executable for a declared event handler.
    pub fn event(&self, name: &str) -> Option<&PinnedExecutable> {
        self.events.get(name)
    }

    /// The pinned executable for a declared startup process.
    pub fn startup(&self, name: &str) -> Option<&PinnedExecutable> {
        self.startup.get(name)
    }

    /// Capture executable contents to bind a subsequent trust approval.
    pub fn current_binary_digests(
        &self,
    ) -> Result<BTreeMap<std::path::PathBuf, ManifestDigest>, LifecycleError> {
        self.binary_digests(self.root_path())
    }

    /// Hash executable contents, rebasing staged plugin-relative paths to their final root.
    fn binary_digests(
        &self,
        final_root: &Path,
    ) -> Result<BTreeMap<std::path::PathBuf, ManifestDigest>, LifecycleError> {
        let mut digests = BTreeMap::new();
        for executable in self
            .actions
            .values()
            .chain(self.commands.values())
            .chain(self.events.values())
            .chain(self.startup.values())
        {
            executable.require_current()?;
            let bytes = executable.0.read_binary()?;
            executable.require_current()?;
            let path = match executable.path().strip_prefix(self.root_path()) {
                Ok(relative) => final_root.join(relative),
                Err(_) => executable.path().to_owned(),
            };
            digests.insert(path, ManifestDigest::of(&bytes));
        }
        Ok(digests)
    }

    /// Recheck source names, the admitted manifest content, and every runtime entrypoint.
    pub fn require_current(&self) -> Result<(), LifecycleError> {
        if ManifestDigest::of(&self.pin.read_manifest()?) != self.digest {
            return Err(LifecycleError::RegistrationChanged);
        }
        for entry in self
            .actions
            .values()
            .chain(self.commands.values())
            .chain(self.events.values())
            .chain(self.startup.values())
        {
            entry.require_current()?;
        }
        Ok(())
    }
}

struct ManifestHeader {
    root: Arc<PinnedDirectory>,
    pin: PinnedFile,
    manifest: PluginManifest,
    digest: ManifestDigest,
}

/// Host-owned conditions for reading a plugin source.
pub struct PluginAdmission {
    platform: Platform,
    version: Version,
    binaries: Option<Arc<PinnedDirectory>>,
}

impl PluginAdmission {
    /// Pin the explicitly approved shipped-binary directory, when one is configured.
    pub fn new(
        platform: Platform,
        version: Version,
        binary_directory: Option<&Path>,
    ) -> Result<Self, LifecycleError> {
        let binaries = binary_directory
            .map(PinnedDirectory::open)
            .transpose()?
            .map(Arc::new);
        Ok(Self {
            platform,
            version,
            binaries,
        })
    }

    /// Validate and pin runtime entries. Build hooks are never executed during admission.
    pub fn admit(&self, source: &Path) -> Result<AdmittedPlugin, LifecycleError> {
        let ManifestHeader {
            root,
            pin,
            manifest,
            digest,
        } = self.manifest_header(source)?;
        manifest.validate_for(self.platform, &self.version)?;
        let actions = self.pin_entries(
            &root,
            manifest
                .actions()
                .iter()
                .map(|hook| (&hook.name, &hook.executable)),
        )?;
        let commands = self.pin_entries(
            &root,
            manifest
                .commands()
                .iter()
                .map(|command| (&command.name, &command.executable)),
        )?;
        let events = self.pin_entries(
            &root,
            manifest
                .events()
                .iter()
                .map(|hook| (&hook.name, &hook.executable)),
        )?;
        let startup = self.pin_entries(
            &root,
            manifest
                .startup()
                .iter()
                .map(|hook| (&hook.name, &hook.executable)),
        )?;
        let admitted = AdmittedPlugin {
            root,
            pin,
            manifest,
            digest,
            actions,
            commands,
            events,
            startup,
        };
        admitted.require_current()?;
        Ok(admitted)
    }

    pub(crate) fn registered_manifest(
        &self,
        record: &PluginRecord,
    ) -> Result<PluginManifest, LifecycleError> {
        let header = self.manifest_header(record.root_path())?;
        if header.manifest.id() != record.id() || header.digest != record.manifest_digest() {
            return Err(LifecycleError::RegistrationChanged);
        }
        Ok(header.manifest)
    }

    fn manifest_header(&self, source: &Path) -> Result<ManifestHeader, LifecycleError> {
        let root = Arc::new(PinnedDirectory::open(source)?);
        let pin = root.pin(MANIFEST_FILE, false)?;
        let bytes = pin.read_manifest()?;
        let text =
            std::str::from_utf8(&bytes).map_err(|_| LifecycleError::InvalidManifestEncoding)?;
        let manifest = PluginManifest::parse(text)?;

        Ok(ManifestHeader {
            root,
            pin,
            manifest,
            digest: ManifestDigest::of(&bytes),
        })
    }

    pub(crate) fn pin_command(
        &self,
        admitted: &AdmittedPlugin,
        command: &crate::manifest::Command,
    ) -> Result<PinnedExecutable, LifecycleError> {
        let mut pins = self.pin_entries(
            &admitted.root,
            std::iter::once((&command.name, &command.executable)),
        )?;
        pins.remove(&command.name)
            .ok_or(LifecycleError::RegistrationChanged)
    }

    fn pin_entries<'a>(
        &self,
        root: &Arc<PinnedDirectory>,
        entries: impl Iterator<Item = (&'a String, &'a Executable)>,
    ) -> Result<BTreeMap<String, PinnedExecutable>, LifecycleError> {
        entries
            .map(|(name, executable)| {
                let pin = match executable.shipped_binary_name() {
                    Some(binary) => self
                        .binaries
                        .as_ref()
                        .ok_or(LifecycleError::MissingBinaryDirectory)?
                        .pin(binary, true)?,
                    None => root.pin(executable.as_str(), true)?,
                };
                Ok((name.clone(), PinnedExecutable(pin)))
            })
            .collect()
    }
}

/// The committed uninstall and any failure to record automatic-install suppression.
#[derive(Debug, Clone)]
pub struct UninstallOutcome {
    /// The removed plugin record.
    pub record: PluginRecord,
    /// Warning when suppression could not be recorded after removal committed.
    pub suppression_warning: Option<String>,
}

/// Owner lifecycle operations over one configured registry scope.
pub struct PluginLifecycle<'a> {
    store: &'a PluginStore,
    admission: &'a PluginAdmission,
}

impl<'a> PluginLifecycle<'a> {
    /// Compose owner lifecycle with the existing store and approved admission roots.
    pub fn new(store: &'a PluginStore, admission: &'a PluginAdmission) -> Self {
        Self { store, admission }
    }

    /// Admit a plugin in place and register it as enabled without copying its source.
    pub fn link(&self, source: &Path, when: DateTime<Utc>) -> Result<PluginRecord, LifecycleError> {
        self.link_with_trust(source, when, PluginTrustTier::Read)
    }

    /// Admit a linked plugin with the owner's explicitly approved trust tier.
    pub fn link_with_trust(
        &self,
        source: &Path,
        when: DateTime<Utc>,
        tier: PluginTrustTier,
    ) -> Result<PluginRecord, LifecycleError> {
        self.link_with_approved_manifest(source, when, tier, None)
    }

    /// Link only if the manifest is the one shown to the owner.
    pub fn link_with_approved_manifest(
        &self,
        source: &Path,
        when: DateTime<Utc>,
        tier: PluginTrustTier,
        expected: Option<ManifestDigest>,
    ) -> Result<PluginRecord, LifecycleError> {
        if source.starts_with(self.store.path()) || self.store.path().starts_with(source) {
            return Err(LifecycleError::OverlappingStorage);
        }
        let admitted = self.admission.admit(source)?;
        if expected.is_some_and(|digest| digest != admitted.manifest_digest()) {
            return Err(LifecycleError::RegistrationChanged);
        }
        let id = admitted.manifest().id();
        if self.store.read()?.get(id).is_some() {
            return Err(LifecycleError::AlreadyRegistered);
        }
        let mut record = PluginRecord::linked(
            id.clone(),
            admitted.root_path().to_path_buf(),
            when,
            admitted.manifest_digest(),
        )?;
        record.set_binary_policy(tier, admitted.binary_digests(admitted.root_path())?);
        self.store.update(|snapshot| {
            if snapshot.get(id).is_some() {
                return Ok(Err(LifecycleError::AlreadyRegistered));
            }
            if let Err(error) = admitted.require_current() {
                return Ok(Err(error));
            }
            self.store.prepare_data_dirs_locked(id)?;
            snapshot.insert(record.clone())?;
            Ok(Ok(record))
        })?
    }

    /// Re-pin the current executables and record the owner's selected tier.
    pub fn set_trust(
        &self,
        id: &PluginId,
        tier: PluginTrustTier,
    ) -> Result<PluginRecord, LifecycleError> {
        self.set_trust_if_unchanged(id, tier, None)
    }

    /// Re-pin only the registration for which the owner approved the tier.
    pub fn set_trust_if_unchanged(
        &self,
        id: &PluginId,
        tier: PluginTrustTier,
        expected: Option<&PluginRecord>,
    ) -> Result<PluginRecord, LifecycleError> {
        self.set_trust_with_approved_digests(id, tier, expected, None)
    }

    /// Commit trust only when the executable contents match the approved snapshot.
    pub fn set_trust_with_approved_digests(
        &self,
        id: &PluginId,
        tier: PluginTrustTier,
        expected: Option<&PluginRecord>,
        approved_digests: Option<&BTreeMap<std::path::PathBuf, ManifestDigest>>,
    ) -> Result<PluginRecord, LifecycleError> {
        self.store.update(|snapshot| {
            let Some(record) = snapshot.get_mut(id) else {
                return Ok(Err(LifecycleError::NotRegistered));
            };
            if expected.is_some_and(|expected| expected != &*record) {
                return Ok(Err(LifecycleError::RegistrationChanged));
            }
            let admitted = match self.admit_record(record) {
                Ok(admitted) => admitted,
                Err(error) => return Ok(Err(error)),
            };
            let digests = match admitted.binary_digests(admitted.root_path()) {
                Ok(digests) => digests,
                Err(error) => return Ok(Err(error)),
            };
            if approved_digests.is_some_and(|approved| approved != &digests) {
                return Ok(Err(LifecycleError::RegistrationChanged));
            }
            if let Err(error) = admitted.require_current() {
                return Ok(Err(error));
            }
            record.set_binary_policy(tier, digests);
            Ok(Ok(record.clone()))
        })?
    }

    /// Remove only a linked registry entry, preserving its source and retained data.
    pub fn unlink(&self, id: &PluginId) -> Result<PluginRecord, LifecycleError> {
        self.store.update(|snapshot| {
            let Some(record) = snapshot.get(id) else {
                return Ok(Err(LifecycleError::NotRegistered));
            };
            if record.source_kind() != PluginSource::Linked {
                return Ok(Err(LifecycleError::WrongSourceKind));
            }
            Ok(snapshot.remove(id).ok_or(LifecycleError::NotRegistered))
        })?
    }

    /// Enable a plugin only if the recorded manifest and runtime entries still admit.
    pub fn enable(&self, id: &PluginId, when: DateTime<Utc>) -> Result<(), LifecycleError> {
        self.store.update(|snapshot| {
            let Some(record) = snapshot.get_mut(id) else {
                return Ok(Err(LifecycleError::NotRegistered));
            };
            match self.admit_record(record) {
                Ok(_) => {
                    record.set_enabled(true, when)?;
                    Ok(Ok(()))
                }
                Err(error) => Ok(Err(error)),
            }
        })?
    }

    /// Disable metadata even if the source has become unavailable.
    pub fn disable(&self, id: &PluginId, when: DateTime<Utc>) -> Result<(), LifecycleError> {
        self.store.update(|snapshot| {
            let Some(record) = snapshot.get_mut(id) else {
                return Ok(Err(LifecycleError::NotRegistered));
            };
            record.set_enabled(false, when)?;
            Ok(Ok(()))
        })?
    }

    /// Load and pin a currently enabled registration for resolution.
    pub fn admit_enabled(&self, id: &PluginId) -> Result<AdmittedPlugin, LifecycleError> {
        self.migrate_legacy(id)?;
        let before = self.store.read()?;
        let record = before.get(id).ok_or(LifecycleError::NotRegistered)?;
        if !record.enabled() {
            return Err(LifecycleError::Disabled);
        }
        let admitted = self.admit_record(record)?;
        if self.store.read()?.get(id) != Some(record) {
            return Err(LifecycleError::RegistrationChanged);
        }
        Ok(admitted)
    }

    /// Preserve the previously admitted scope ceiling for a pre-tier registration.
    pub fn migrate_legacy(&self, id: &PluginId) -> Result<(), LifecycleError> {
        if self
            .store
            .read()?
            .get(id)
            .ok_or(LifecycleError::NotRegistered)?
            .trust_tier()
            .is_some()
        {
            return Ok(());
        }
        self.store.update(|snapshot| {
            let Some(record) = snapshot.get_mut(id) else {
                return Ok(Err(LifecycleError::NotRegistered));
            };
            if record.trust_tier().is_some() {
                return Ok(Ok(()));
            }
            let admitted = match self.admit_record(record) {
                Ok(admitted) => admitted,
                Err(error) => return Ok(Err(error)),
            };
            let digests = match admitted.binary_digests(admitted.root_path()) {
                Ok(digests) => digests,
                Err(error) => return Ok(Err(error)),
            };
            if let Err(error) = admitted.require_current() {
                return Ok(Err(error));
            }
            let tier = match admitted.manifest().required_trust_tier() {
                Ok(tier) => tier,
                Err(error) => return Ok(Err(error.into())),
            };
            record.set_binary_policy(tier, digests);
            record.mark_trust_tier_migrated();
            Ok(Ok(()))
        })?
    }

    pub(crate) fn admit_record(
        &self,
        record: &PluginRecord,
    ) -> Result<AdmittedPlugin, LifecycleError> {
        let admitted = self.admission.admit(record.root_path())?;
        if admitted.manifest().id() != record.id()
            || admitted.manifest_digest() != record.manifest_digest()
        {
            return Err(LifecycleError::RegistrationChanged);
        }
        Ok(admitted)
    }
}
