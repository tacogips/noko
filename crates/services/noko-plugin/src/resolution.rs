//! Deterministic workflow action resolution over trusted registry snapshots.

use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

use thiserror::Error;

use crate::{
    catalog::{self, BUILTIN_WORKFLOW_IDS},
    lifecycle::{AdmittedPlugin, PinnedExecutable, PluginAdmission, PluginLifecycle},
    manifest::{Action, Command, PluginId, SandboxMode, reserved_name},
    registry::{PluginRecord, PluginStoragePaths, PluginStore, RegistrySnapshot},
};

/// Resolution failures suitable for display without revealing input aliases or local paths.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum PluginResolutionError {
    #[error("workflow plugin identifier is excluded")]
    ExcludedIdentifier,
    #[error("invalid workflow plugin identifier")]
    InvalidIdentifier,
    #[error("workflow plugin is not registered")]
    NotFound,
    #[error("workflow plugin is disabled")]
    Disabled,
    #[error("multiple enabled actions match the workflow plugin identifier")]
    AmbiguousBinding,
    #[error("workflow plugin registry is unavailable or changed during resolution")]
    RegistryUnavailable,
    #[error("an enabled plugin registration could not be verified")]
    RegistrationUnavailable,
    #[error("workflow plugin does not match its official action and executable tier")]
    OfficialBindingMismatch,
    #[error("plugin does not declare any commands")]
    CommandNotSupported,
}

/// A canonical built-in or an admitted external action.
pub enum ResolvedWorkflowAction {
    Builtin(&'static str),
    External(Box<ResolvedAction>),
}

impl ResolvedWorkflowAction {
    /// The canonical identifier regardless of which input spelling was used.
    pub fn workflow_id(&self) -> &str {
        match self {
            Self::Builtin(id) => id,
            Self::External(action) => action.workflow_id(),
        }
    }

    /// Published input schema for built-in actions, if one exists.
    pub fn builtin_input_schema(&self) -> Option<serde_json::Value> {
        match self {
            Self::Builtin(id) => catalog::builtin_input_schema(id),
            Self::External(_) => None,
        }
    }
}

/// A manifest-pinned external workflow action, independent of caller arguments.
pub struct ResolvedAction {
    workflow_id: String,
    admitted: AdmittedPlugin,
    action_index: usize,
    executable: PathBuf,
    executable_identity: noko_fsafe::Identity,
    storage: PluginStoragePaths,
}

impl ResolvedAction {
    /// Canonical workflow identifier.
    pub fn workflow_id(&self) -> &str {
        &self.workflow_id
    }

    /// Registration identifier of the admitted plugin.
    pub fn plugin_id(&self) -> &PluginId {
        self.admitted.manifest().id()
    }

    /// Canonical action name declared by the manifest.
    pub fn action_name(&self) -> &str {
        &self.action().name
    }

    /// Pinned root used for the plugin's working directory.
    pub fn plugin_root(&self) -> &Path {
        self.admitted.root_path()
    }

    /// Executable path bound during admission.
    pub fn pinned_executable(&self) -> &Path {
        &self.executable
    }

    pub(crate) fn executable_identity(&self) -> noko_fsafe::Identity {
        self.executable_identity
    }

    pub(crate) fn executable_digest(
        &self,
    ) -> Result<crate::registry::ManifestDigest, PluginResolutionError> {
        self.admitted
            .action(self.action_name())
            .ok_or(PluginResolutionError::RegistrationUnavailable)?
            .binary_digest()
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)
    }

    pub(crate) fn storage_paths(&self) -> &PluginStoragePaths {
        &self.storage
    }

    /// Version of the admitted manifest.
    pub fn version(&self) -> String {
        self.admitted.manifest().version().to_string()
    }

    /// Digest of the exact admitted manifest bytes.
    pub fn manifest_digest(&self) -> String {
        self.admitted.manifest_digest().to_string()
    }

    /// The fixed manifest argument prefix.
    pub fn fixed_args(&self) -> &[String] {
        &self.action().args
    }

    /// Scopes declared by the manifest before any caller-policy intersection.
    pub fn declared_host_scopes(&self) -> &[String] {
        &self.action().host_scopes
    }

    /// Mandatory confinement mode declared by the manifest.
    pub fn sandbox_mode(&self) -> SandboxMode {
        self.action().sandbox
    }

    /// The manifest's optional action deadline.
    pub fn timeout_seconds(&self) -> Option<u64> {
        self.action().timeout_seconds
    }

    /// The action deadline with the manifest default applied.
    pub fn effective_timeout_seconds(&self) -> u64 {
        self.action().effective_timeout_seconds()
    }

    /// Revalidate the retained filesystem pins before handing off the executable.
    pub fn require_current(&self) -> Result<(), PluginResolutionError> {
        self.admitted
            .require_current()
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)
    }

    fn action(&self) -> &Action {
        &self.admitted.manifest().actions()[self.action_index]
    }
}

/// Check whether an explicitly selected plugin supports command execution.
pub fn require_command_support(
    manifest: &crate::manifest::PluginManifest,
) -> Result<(), PluginResolutionError> {
    if manifest.supports_commands() {
        Ok(())
    } else {
        Err(PluginResolutionError::CommandNotSupported)
    }
}

/// A command selected from an enabled registration with its executable pinned.
pub struct ResolvedCommand {
    admitted: AdmittedPlugin,
    command_index: usize,
    executable: PinnedExecutable,
    storage: PluginStoragePaths,
}

impl ResolvedCommand {
    /// The selected manifest entry, including its fixed arguments and scopes.
    pub fn command(&self) -> &Command {
        &self.admitted.manifest().commands()[self.command_index]
    }

    /// The registered plugin identifier.
    pub fn plugin_id(&self) -> &PluginId {
        self.admitted.manifest().id()
    }

    /// The executable pinned under the plugin or approved binary root.
    pub fn pinned_executable(&self) -> &Path {
        self.executable.path()
    }

    pub(crate) fn executable_identity(&self) -> noko_fsafe::Identity {
        self.executable.identity()
    }

    pub(crate) fn executable_digest(
        &self,
    ) -> Result<crate::registry::ManifestDigest, PluginResolutionError> {
        self.executable
            .binary_digest()
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)
    }

    pub(crate) fn plugin_root(&self) -> &Path {
        self.admitted.root_path()
    }

    /// Host-derived plugin configuration, state, and log paths.
    pub fn storage_paths(&self) -> &PluginStoragePaths {
        &self.storage
    }

    /// Revalidate the manifest and pinned executable before use.
    pub fn require_current(&self) -> Result<(), PluginResolutionError> {
        self.admitted
            .require_current()
            .and_then(|()| self.executable.require_current())
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)
    }
}

/// Caller-supplied catalog metadata. The caller must authenticate the catalog,
/// bind the manifest to its immutable release, and enforce freshness before use.
/// This type alone does not confer download or execution authority.
pub struct AvailableCommandPackage<'a> {
    /// Scope in which this package would be installed.
    pub store: &'a PluginStore,
    /// Manifest authenticated by the catalog owner.
    pub manifest: &'a crate::manifest::PluginManifest,
    /// Whether automatic installation has been explicitly suppressed.
    pub auto_install_suppressed: bool,
}

/// Either an admitted command or catalog metadata that still requires installation.
pub enum ResolvedExecTarget<'a> {
    Installed(Box<ResolvedCommand>),
    Available {
        package: &'a AvailableCommandPackage<'a>,
        command: &'a Command,
    },
}

/// Resolves canonical names over explicitly configured user and project scopes.
pub struct PluginResolver<'a> {
    stores: &'a [&'a PluginStore],
    admission: &'a PluginAdmission,
}

struct Candidate<'a> {
    store: &'a PluginStore,
    record: &'a PluginRecord,
    action_index: usize,
    action: Action,
}

impl<'a> PluginResolver<'a> {
    /// Construct a resolver that never consults process environment or plugin crates.
    pub fn new(stores: &'a [&'a PluginStore], admission: &'a PluginAdmission) -> Self {
        Self { stores, admission }
    }

    /// Resolve by exclusion, then built-in priority, then an unambiguous enabled binding.
    pub fn resolve(&self, input: &str) -> Result<ResolvedWorkflowAction, PluginResolutionError> {
        self.resolve_inner(input, false)
    }

    /// Resolve an explicitly authorized manifest action, including the official
    /// web collector whose identifier is also reserved as a built-in.
    /// Other built-in identifiers retain their normal precedence.
    pub fn resolve_manifest_action(
        &self,
        input: &str,
    ) -> Result<ResolvedWorkflowAction, PluginResolutionError> {
        self.resolve_inner(input, true)
    }

    /// Resolve registered and caller-authenticated available catalog candidates.
    ///
    /// Available results are metadata only, not permission to download or spawn.
    /// A registration in the same store shadows its catalog entry, including
    /// disabled registrations. Catalog freshness and release verification are
    /// the caller's responsibility.
    pub fn resolve_command_with_available<'b>(
        &self,
        name: &str,
        available: &'b [AvailableCommandPackage<'b>],
    ) -> Result<ResolvedExecTarget<'b>, PluginResolutionError> {
        let mut snapshots = Vec::new();
        for store in self.stores.iter().copied() {
            if !snapshots
                .iter()
                .any(|(path, _): &(&Path, RegistrySnapshot)| *path == store.path())
            {
                snapshots.push((store.path(), read_registry(store)?));
            }
        }
        let registered = self.resolve_command(name);
        if !matches!(
            registered,
            Ok(_) | Err(PluginResolutionError::NotFound | PluginResolutionError::Disabled)
        ) {
            return Err(registered
                .err()
                .unwrap_or(PluginResolutionError::RegistrationUnavailable));
        }
        let mut candidate = None;
        let mut suppressed = false;
        for package in available {
            let Some((_, snapshot)) = snapshots
                .iter()
                .find(|(path, _)| *path == package.store.path())
            else {
                return Err(PluginResolutionError::RegistryUnavailable);
            };
            // Existing registration is authoritative for this scope and ID.
            if snapshot.get(package.manifest.id()).is_some() {
                continue;
            }
            for command in package
                .manifest
                .commands()
                .iter()
                .filter(|command| command.name == name)
            {
                if package.auto_install_suppressed {
                    suppressed = true;
                    continue;
                }
                if candidate.is_some() || registered.is_ok() {
                    return Err(PluginResolutionError::AmbiguousBinding);
                }
                candidate = Some((package, command));
            }
        }
        for store in self.stores.iter().copied() {
            let Some((_, snapshot)) = snapshots.iter().find(|(path, _)| *path == store.path())
            else {
                return Err(PluginResolutionError::RegistryUnavailable);
            };
            if read_registry(store)? != *snapshot {
                return Err(PluginResolutionError::RegistryUnavailable);
            }
        }
        if let Some((package, command)) = candidate {
            return Ok(ResolvedExecTarget::Available { package, command });
        }
        match registered {
            Ok(command) => Ok(ResolvedExecTarget::Installed(Box::new(command))),
            Err(PluginResolutionError::NotFound) if suppressed => {
                Err(PluginResolutionError::Disabled)
            }
            Err(error) => Err(error),
        }
    }

    /// Resolve a command across enabled registered plugins without PATH lookup.
    pub fn resolve_command(&self, name: &str) -> Result<ResolvedCommand, PluginResolutionError> {
        if reserved_name(name) {
            return Err(PluginResolutionError::ExcludedIdentifier);
        }
        if name.len() > 63
            || !name
                .bytes()
                .next()
                .is_some_and(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
            || !name
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        {
            return Err(PluginResolutionError::InvalidIdentifier);
        }
        let mut seen = BTreeSet::new();
        let snapshots = self
            .stores
            .iter()
            .copied()
            .filter(|store| seen.insert(store.path()))
            .map(|store| read_registry(store).map(|snapshot| (store, snapshot)))
            .collect::<Result<Vec<_>, _>>()?;
        let mut selected = None;
        let mut disabled = false;
        let mut unavailable = false;
        for (store, snapshot) in &snapshots {
            for record in snapshot.records() {
                let manifest = match self.admission.registered_manifest(record) {
                    Ok(manifest) => manifest,
                    Err(_) => {
                        unavailable |= record.enabled();
                        continue;
                    }
                };
                for (index, command) in manifest.commands().iter().enumerate() {
                    if command.name != name {
                        continue;
                    }
                    if !record.enabled() {
                        disabled = true;
                        continue;
                    }
                    if selected.is_some() {
                        return Err(PluginResolutionError::AmbiguousBinding);
                    }
                    selected = Some((*store, record, index, command.clone()));
                }
            }
        }
        if unavailable {
            return Err(PluginResolutionError::RegistrationUnavailable);
        }
        let (store, record, index, command) = selected.ok_or(if disabled {
            PluginResolutionError::Disabled
        } else {
            PluginResolutionError::NotFound
        })?;
        if record.trust_tier().is_none() {
            PluginLifecycle::new(store, self.admission)
                .migrate_legacy(record.id())
                .map_err(|_| PluginResolutionError::RegistrationUnavailable)?;
            return self.resolve_command(name);
        }
        let admitted = PluginLifecycle::new(store, self.admission)
            .admit_record(record)
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)?;
        if admitted.manifest().commands().get(index) != Some(&command) {
            return Err(PluginResolutionError::RegistrationUnavailable);
        }
        let executable = self
            .admission
            .pin_command(&admitted, &command)
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)?;
        for (store, snapshot) in &snapshots {
            if read_registry(store)? != *snapshot {
                return Err(PluginResolutionError::RegistryUnavailable);
            }
        }
        let result = ResolvedCommand {
            admitted,
            command_index: index,
            executable,
            storage: store.paths(record.id()),
        };
        result.require_current()?;
        Ok(result)
    }

    fn resolve_inner(
        &self,
        input: &str,
        manifest_action: bool,
    ) -> Result<ResolvedWorkflowAction, PluginResolutionError> {
        let workflow_id = canonical_workflow_id(input)?;
        if !(manifest_action && workflow_id == "noko/web-collect")
            && let Ok(index) = BUILTIN_WORKFLOW_IDS.binary_search(&workflow_id.as_str())
        {
            return Ok(ResolvedWorkflowAction::Builtin(BUILTIN_WORKFLOW_IDS[index]));
        }

        let mut seen = BTreeSet::new();
        let snapshots = self
            .stores
            .iter()
            .copied()
            .filter(|store| seen.insert(store.path()))
            .map(|store| read_registry(store).map(|snapshot| (store, snapshot)))
            .collect::<Result<Vec<_>, _>>()?;

        let selected = self.find_candidate(&workflow_id, &snapshots)?;
        if selected.record.trust_tier().is_none() {
            PluginLifecycle::new(selected.store, self.admission)
                .migrate_legacy(selected.record.id())
                .map_err(|_| PluginResolutionError::RegistrationUnavailable)?;
            return self.resolve_inner(input, manifest_action);
        }
        require_official_binding(&workflow_id, selected.record.id(), &selected.action)?;
        let admitted = PluginLifecycle::new(selected.store, self.admission)
            .admit_record(selected.record)
            .map_err(|_| PluginResolutionError::RegistrationUnavailable)?;
        let action = admitted
            .manifest()
            .actions()
            .get(selected.action_index)
            .filter(|action| *action == &selected.action)
            .ok_or(PluginResolutionError::RegistrationUnavailable)?;
        let pin = admitted
            .action(&action.name)
            .ok_or(PluginResolutionError::RegistrationUnavailable)?;
        let executable = pin.path().to_owned();
        let executable_identity = pin.identity();

        // Detect changes to the chosen registration or another scope while
        // the admitted filesystem pins were being acquired.
        for (store, snapshot) in &snapshots {
            if read_registry(store)? != *snapshot {
                return Err(PluginResolutionError::RegistryUnavailable);
            }
        }

        let resolution = ResolvedAction {
            workflow_id,
            admitted,
            action_index: selected.action_index,
            executable,
            executable_identity,
            storage: selected.store.paths(selected.record.id()),
        };
        resolution.require_current()?;
        Ok(ResolvedWorkflowAction::External(Box::new(resolution)))
    }

    fn find_candidate<'b>(
        &self,
        workflow_id: &str,
        snapshots: &'b [(&'a PluginStore, RegistrySnapshot)],
    ) -> Result<Candidate<'b>, PluginResolutionError> {
        let mut selected = None;
        let mut disabled = false;
        let mut unavailable = false;
        for (store, snapshot) in snapshots {
            for record in snapshot.records() {
                let manifest = match self.admission.registered_manifest(record) {
                    Ok(manifest) => manifest,
                    Err(_) => {
                        unavailable |= record.enabled();
                        continue;
                    }
                };
                for (action_index, action) in manifest.actions().iter().enumerate() {
                    if !action_matches(action, workflow_id) {
                        continue;
                    }
                    if !record.enabled() {
                        disabled = true;
                        continue;
                    }
                    if selected.is_some() {
                        return Err(PluginResolutionError::AmbiguousBinding);
                    }
                    selected = Some(Candidate {
                        store,
                        record,
                        action_index,
                        action: action.clone(),
                    });
                }
            }
        }

        if unavailable {
            return Err(PluginResolutionError::RegistrationUnavailable);
        }
        selected.ok_or(if disabled {
            PluginResolutionError::Disabled
        } else {
            PluginResolutionError::NotFound
        })
    }
}

fn read_registry(store: &PluginStore) -> Result<RegistrySnapshot, PluginResolutionError> {
    store
        .read()
        .map_err(|_| PluginResolutionError::RegistryUnavailable)
}

fn action_matches(action: &Action, workflow_id: &str) -> bool {
    action
        .workflow_ids
        .iter()
        .any(|id| canonical_workflow_id(id).is_ok_and(|id| id == workflow_id))
}

/// Validate that a catalogued official workflow is bound to its designated action.
pub fn require_official_binding(
    workflow_id: &str,
    id: &PluginId,
    action: &Action,
) -> Result<(), PluginResolutionError> {
    let canonical = canonical_workflow_id(workflow_id)?;
    if let Some(expected) = catalog::official_binding(&canonical)
        && (id.as_str() != expected.plugin_id
            || action.name != expected.action
            || action.executable.shipped_binary_name() != Some(expected.executable)
            || (canonical == "noko/web-collect" && !action.args.is_empty())
            || action.host_scopes.len() != expected.declared_host_scopes.len()
            || !expected
                .declared_host_scopes
                .iter()
                .all(|scope| action.host_scopes.iter().any(|declared| declared == scope)))
    {
        return Err(PluginResolutionError::OfficialBindingMismatch);
    }
    Ok(())
}

fn canonical_workflow_id(input: &str) -> Result<String, PluginResolutionError> {
    let Some((namespace, slug)) = input.split_once('/') else {
        return canonical_slug(input).map(|slug| format!("noko/{slug}"));
    };
    if matches!(namespace, "noko" | "riela" | "vemna" | "kaiba" | "apple") {
        return canonical_slug(input).map(|slug| format!("noko/{slug}"));
    }
    let valid = |part: &str| {
        part.len() <= 63
            && part
                .bytes()
                .next()
                .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
            && part
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    };
    if !valid(namespace) || !valid(slug) {
        return Err(PluginResolutionError::InvalidIdentifier);
    }
    Ok(input.to_owned())
}

fn canonical_slug(input: &str) -> Result<&str, PluginResolutionError> {
    let (namespace, slug) = match input.split_once('/') {
        Some(parts) => parts,
        None if matches!(input, "mail-gateway" | "mail-gateway-read") => ("noko", input),
        None => return Err(PluginResolutionError::InvalidIdentifier),
    };
    if namespace == "kaiba" {
        return Err(PluginResolutionError::ExcludedIdentifier);
    }
    let legacy = matches!(namespace, "riela" | "vemna");
    if namespace != "noko" && !legacy {
        return Err(PluginResolutionError::InvalidIdentifier);
    }
    let starts_like_slug = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    if slug.len() > 63
        || !slug.bytes().next().is_some_and(starts_like_slug)
        || !slug
            .bytes()
            .all(|byte| starts_like_slug(byte) || byte == b'-')
    {
        return Err(PluginResolutionError::InvalidIdentifier);
    }
    if slug == "apple"
        || slug.starts_with("apple-")
        || matches!(
            slug,
            "calendar-list"
                | "event-search"
                | "event-get"
                | "event-create"
                | "event-update"
                | "event-delete"
                | "event-alarms-set"
        )
        || (legacy && (slug.starts_with("calendar-") || slug.starts_with("event-")))
    {
        return Err(PluginResolutionError::ExcludedIdentifier);
    }
    Ok(catalog::legacy_target(slug).unwrap_or(slug))
}
