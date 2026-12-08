//! Configured, descriptor-pinned workflow discovery.
mod receipt;
mod resolved;
pub(crate) mod witness;
use super::{
    ResolveError, WorkflowCandidate, WorkflowQuery, WorkflowRank, WorkflowScope, resolve_workflow,
};
use crate::{
    IntegrityStatus, PackageManifestView, WorkflowEntry,
    activation::{ActivationError, ActivationStore, OriginId},
    mutable::{MutableError, MutableRegistry, store::CatalogSession},
};
use noko_fsafe::{FileKind, FsafeError, Root};
use noko_workflow::model::AuthoredWorkflow;
use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
    sync::Mutex,
};

/// Explicit source scope, including for direct sources.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum CatalogScope {
    Project,
    User,
}
/// Source identity used for activation and selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum CatalogSource {
    Authored,
    Package,
    Mutable,
    Direct,
}
/// A registry-owned view of a package and its installation root.
#[derive(Debug, Clone)]
pub struct CatalogPackage {
    pub scope: CatalogScope,
    pub root: PathBuf,
    pub manifest: PackageManifestView,
}
/// Package port must verify the installed tree under its own pinned lock before returning bytes.
pub trait PackageReader: Send + Sync {
    fn read_verified(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
    ) -> Result<Vec<u8>, CatalogError>;

    /// Verify the configured installation and invoke the visitor once with
    /// its pinned package root while the package verification lock remains held.
    /// Return a digest mismatch if the installed tree no longer verifies.
    fn with_verified_installation(
        &self,
        _package: &CatalogPackage,
        _workflow_id: &str,
        _visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        Err(CatalogError::UnsupportedPackageClosure)
    }

    /// Return a durable canonical workflow locator from verified package admission.
    ///
    /// The package manager must bind this absolute, normalized locator to the
    /// exact configured installation and manifest workflow under its package
    /// verification lock. Persist the descriptor-observed spelling so it remains
    /// available after disappearance or process restart. This evidence identifies
    /// an unavailable origin for activation and grants no access to the tree.
    fn canonical_workflow_locator(
        &self,
        _package: &CatalogPackage,
        _workflow: &WorkflowEntry,
    ) -> Result<Option<PathBuf>, CatalogError> {
        Ok(None)
    }
}
/// An explicitly selected direct source, never discovered by path fallback.
#[derive(Debug, Clone)]
pub struct DirectSource {
    pub scope: CatalogScope,
    pub name: String,
    pub directory: PathBuf,
}
/// Catalog metadata. The locator remains private to registry operations.
#[derive(Debug, Clone)]
pub struct CatalogEntry {
    pub candidate: WorkflowCandidate,
    pub workflow_id: String,
    pub scope: CatalogScope,
    pub source: CatalogSource,
    pub mutable: bool,
    locator: PathBuf,
    identity: noko_fsafe::Identity,
    package: Option<PackageLocation>,
    pub(crate) unavailable: bool,
    origin_known: bool,
}

impl CatalogEntry {
    pub(crate) fn directory_identity(&self) -> noko_fsafe::Identity {
        self.identity
    }
}

#[derive(Debug, Clone)]
struct PackageLocation {
    package_index: usize,
    workflow_index: usize,
    identity: noko_fsafe::Identity,
}

/// Catalog discovery or selection failure.
#[derive(Debug, thiserror::Error)]
pub enum CatalogError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Mutable(#[from] MutableError),
    #[error(transparent)]
    Activation(#[from] ActivationError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Bundle(#[from] crate::bundle::resolved::BundleError),
    #[error("catalog selection failed: {0:?}")]
    Resolve(ResolveError),
    #[error("invalid catalog source")]
    InvalidSource,
    #[error("installed package does not provide verified closure evidence")]
    UnsupportedPackageClosure,
    #[error("DUPLICATE_WORKFLOW")]
    DuplicateWorkflow,
}
/// Filesystem catalog configured for one project and workflow home.
pub struct Catalog {
    project: PathBuf,
    home: PathBuf,
    registry: MutableRegistry,
    packages: Vec<CatalogPackage>,
    direct: Vec<DirectSource>,
    package_reader: Option<std::sync::Arc<dyn PackageReader>>,
    package_locators: Mutex<BTreeMap<(usize, usize), PathBuf>>,
}
impl Catalog {
    pub fn new(project: PathBuf, workflow_home: PathBuf, registry: MutableRegistry) -> Self {
        Self {
            project,
            home: workflow_home,
            registry,
            packages: Vec::new(),
            direct: Vec::new(),
            package_reader: None,
            package_locators: Mutex::default(),
        }
    }
    pub(crate) fn matches_registry(&self, registry: &MutableRegistry) -> bool {
        self.registry.same_configuration(registry)
    }
    pub(crate) fn bind_registry(&mut self, registry: &MutableRegistry) -> bool {
        if !self.registry.same_configuration(registry) {
            return false;
        }
        self.registry = registry.clone();
        true
    }
    pub fn with_packages(mut self, packages: Vec<CatalogPackage>) -> Self {
        let mut locators = BTreeMap::new();
        for (package_index, package) in packages.iter().enumerate() {
            let Ok(root) = Root::open(&package.root, true, None) else {
                continue;
            };
            for (workflow_index, workflow) in package.manifest.workflows.iter().enumerate() {
                if let Some(relative) = workflow.path.to_str()
                    && let Ok(directory) = root.open_dir(relative)
                    && let Ok(locator) = directory.stable_path()
                {
                    locators.insert((package_index, workflow_index), locator);
                }
            }
        }
        self.packages = packages;
        self.package_locators = Mutex::new(locators);
        self
    }
    pub fn with_package_reader(mut self, reader: std::sync::Arc<dyn PackageReader>) -> Self {
        self.package_reader = Some(reader);
        self
    }
    pub fn with_direct_sources(mut self, sources: Vec<DirectSource>) -> Self {
        self.direct = sources;
        self
    }
    /// Inventory under the catalog lock; mutable recovery is run on session entry.
    pub fn list(&self) -> Result<Vec<CatalogEntry>, CatalogError> {
        let session = self.optional_session()?;
        self.list_locked(session.as_ref())
    }
    pub(crate) fn optional_session(&self) -> Result<Option<CatalogSession<'_>>, CatalogError> {
        let expected = self.home.join("temporary-workflows");
        if self.registry.directory.components().collect::<Vec<_>>()
            != expected.components().collect::<Vec<_>>()
        {
            return Err(CatalogError::InvalidSource);
        }
        match Root::open(&expected, true, None) {
            Ok(expected_root) => {
                let session = self.registry.catalog_session()?;
                if expected_root.identity() != session.registry.identity() {
                    return Err(CatalogError::InvalidSource);
                }
                Ok(Some(session))
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    }
    pub(crate) fn list_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
    ) -> Result<Vec<CatalogEntry>, CatalogError> {
        self.inventory_locked(session, false)
    }
    pub(crate) fn compact_list_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
    ) -> Result<Vec<CatalogEntry>, CatalogError> {
        self.inventory_locked(session, true)
    }
    /// Inventory user mutable workflows without opening other configured sources.
    pub(crate) fn mutable_list_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
    ) -> Result<Vec<(CatalogEntry, Option<String>)>, CatalogError> {
        let Some(session) = session else {
            return Ok(Vec::new());
        };
        if !std::ptr::eq(session.owner, &self.registry) {
            return Err(CatalogError::InvalidSource);
        }
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let mut entries = Vec::new();
        for name in session.registry.names_at("")? {
            if let Some(entry) = self.mutable_entry(session, &activation, &name)? {
                entries.push(entry);
            }
        }
        Ok(entries)
    }

    fn mutable_entry(
        &self,
        session: &CatalogSession<'_>,
        activation: &ActivationStore,
        name: &str,
    ) -> Result<Option<(CatalogEntry, Option<String>)>, CatalogError> {
        if name == ".registry-state" {
            return Ok(None);
        }
        let Some((directory, workflow)) = candidate_directory(&session.registry, name)? else {
            return Ok(None);
        };
        if workflow.id.as_str() != name {
            return Ok(None);
        }
        let mut entry = make_entry_with_identity(
            name.to_owned(),
            name.to_owned(),
            CatalogScope::User,
            CatalogSource::Mutable,
            (directory.stable_path()?, directory.identity()),
            IntegrityStatus::Verified,
            activation,
        )?;
        entry.candidate.origin_id = self.registry.origin(name);
        entry.candidate.active =
            activation.is_active(&OriginId(entry.candidate.origin_id.clone()))?;
        Ok(Some((entry, workflow.description)))
    }

    /// Resolve the requested mutable origin without falling back to another source.
    pub(crate) fn resolve_mutable_locked(
        &self,
        session: &CatalogSession<'_>,
        query: &WorkflowQuery,
    ) -> Result<CatalogEntry, CatalogError> {
        if !std::ptr::eq(session.owner, &self.registry) || query.scope != WorkflowScope::User {
            return Err(CatalogError::InvalidSource);
        }
        let invalid = || CatalogError::Resolve(ResolveError::InvalidOrigin);
        if !noko_fsafe::valid_component(query.name.as_bytes())
            || query.origin_id.as_deref() != Some(self.registry.origin(&query.name).as_str())
        {
            return Err(invalid());
        }
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let (entry, _) = match self.mutable_entry(session, &activation, &query.name) {
            Ok(Some(entry)) => entry,
            Ok(None) => return Err(invalid()),
            Err(CatalogError::Filesystem(FsafeError::Io { source, .. }))
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Err(invalid());
            }
            Err(error) => return Err(error),
        };
        if !query.include_deactivated && !entry.candidate.active {
            return Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated));
        }
        Ok(entry)
    }

    fn inventory_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        allow_missing_packages: bool,
    ) -> Result<Vec<CatalogEntry>, CatalogError> {
        if session.is_some_and(|held| !std::ptr::eq(held.owner, &self.registry)) {
            return Err(CatalogError::InvalidSource);
        }
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let mut entries = Vec::new();
        self.discover(
            &self.project.join(".noko/workflows"),
            CatalogScope::Project,
            CatalogSource::Authored,
            &activation,
            &mut entries,
        )?;
        self.discover(
            &self.home.join("workflows"),
            CatalogScope::User,
            CatalogSource::Authored,
            &activation,
            &mut entries,
        )?;
        entries.extend(
            self.mutable_list_locked(session)?
                .into_iter()
                .map(|(entry, _)| entry),
        );
        for (package_index, package) in self.packages.iter().enumerate() {
            let root = match Root::open(&package.root, true, None) {
                Ok(root) => Some(root),
                Err(FsafeError::Io { source, .. })
                    if allow_missing_packages && source.kind() == std::io::ErrorKind::NotFound =>
                {
                    None
                }
                Err(error) => return Err(error.into()),
            };
            for (workflow_index, workflow) in package.manifest.workflows.iter().enumerate() {
                if !workflow
                    .path
                    .components()
                    .all(|c| matches!(c, Component::Normal(_) | Component::CurDir))
                {
                    return Err(CatalogError::InvalidSource);
                }
                let relative = workflow.path.to_str().ok_or(CatalogError::InvalidSource)?;
                let directory = match &root {
                    Some(root) => match root.open_dir(relative) {
                        Ok(directory) => Some(directory),
                        Err(FsafeError::Io { source, .. })
                            if allow_missing_packages
                                && source.kind() == std::io::ErrorKind::NotFound =>
                        {
                            None
                        }
                        Err(error) => return Err(error.into()),
                    },
                    None => None,
                };
                let key = (package_index, workflow_index);
                let Some(directory) = directory else {
                    let locator = self.unavailable_package_locator(key, package, workflow)?;
                    let origin_known = locator.is_some();
                    let locator = match locator {
                        Some(locator) => locator,
                        None => missing_location(&package.root.join(&workflow.path))?,
                    };
                    let mut entry = make_unavailable_package_entry(
                        package,
                        workflow.id.clone(),
                        locator,
                        &activation,
                    )?;
                    entry.unavailable = true;
                    entry.origin_known = origin_known;
                    // The fallback path preserves rank only. Its guessed origin
                    // cannot apply an activation record or match an exact query.
                    if !origin_known {
                        entry.candidate.active = true;
                    }
                    entries.push(entry);
                    continue;
                };
                let root = root.as_ref().ok_or(CatalogError::InvalidSource)?;
                let locator = directory.stable_path()?;
                let mut entry = make_entry(
                    package.manifest.name.clone(),
                    workflow.id.clone(),
                    package.scope,
                    CatalogSource::Package,
                    locator.clone(),
                    package.manifest.integrity,
                    &activation,
                )?;
                if entry.identity != directory.identity() {
                    return Err(CatalogError::InvalidSource);
                }
                self.package_locators
                    .lock()
                    .map_err(|_| CatalogError::InvalidSource)?
                    .insert(key, locator);
                entry.package = Some(PackageLocation {
                    package_index,
                    workflow_index,
                    identity: root.identity(),
                });
                entries.push(entry);
            }
        }
        for direct in &self.direct {
            let root = Root::open(&direct.directory, true, None)?;
            let workflow: AuthoredWorkflow =
                serde_json::from_slice(&root.read_file("workflow.json", 16 * 1024 * 1024)?)?;
            entries.push(make_entry(
                direct.name.clone(),
                workflow.id.as_str().to_owned(),
                direct.scope,
                CatalogSource::Direct,
                root.stable_path()?,
                IntegrityStatus::Verified,
                &activation,
            )?);
        }
        entries.sort_by(|a, b| {
            (
                a.candidate.rank,
                &a.candidate.workflow_name,
                &a.candidate.origin_id,
            )
                .cmp(&(
                    b.candidate.rank,
                    &b.candidate.workflow_name,
                    &b.candidate.origin_id,
                ))
        });
        Ok(entries)
    }
    fn discover(
        &self,
        path: &Path,
        scope: CatalogScope,
        source: CatalogSource,
        activation: &ActivationStore,
        output: &mut Vec<CatalogEntry>,
    ) -> Result<(), CatalogError> {
        let root = match Root::open(path, true, None) {
            Ok(root) => root,
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                return Ok(());
            }
            Err(e) => return Err(e.into()),
        };
        for name in root.names_at("")? {
            let Some((directory, workflow)) = candidate_directory(&root, &name)? else {
                continue;
            };
            output.push(make_entry(
                name,
                workflow.id.as_str().to_owned(),
                scope,
                source,
                directory.stable_path()?,
                IntegrityStatus::Verified,
                activation,
            )?);
        }
        Ok(())
    }
    /// Resolve the configured inventory with exact scope and activation semantics.
    pub fn resolve(&self, query: &WorkflowQuery) -> Result<CatalogEntry, CatalogError> {
        let session = self.optional_session()?;
        self.resolve_locked(session.as_ref(), query)
    }
    pub(crate) fn resolve_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        query: &WorkflowQuery,
    ) -> Result<CatalogEntry, CatalogError> {
        let entries = self.list_locked(session)?;
        let candidates: Vec<_> = entries
            .iter()
            .filter(|e| match query.scope {
                WorkflowScope::Project => e.scope == CatalogScope::Project,
                WorkflowScope::User => e.scope == CatalogScope::User,
                WorkflowScope::Auto => true,
            })
            .map(|e| e.candidate.clone())
            .collect();
        let mut scoped = query.clone();
        scoped.scope = WorkflowScope::Auto;
        let selected = resolve_workflow(&scoped, &candidates).map_err(CatalogError::Resolve)?;
        entries
            .into_iter()
            .find(|entry| entry.candidate == *selected)
            .ok_or(CatalogError::InvalidSource)
    }
    fn unavailable_package_locator(
        &self,
        key: (usize, usize),
        package: &CatalogPackage,
        workflow: &WorkflowEntry,
    ) -> Result<Option<PathBuf>, CatalogError> {
        if let Some(locator) = self
            .package_locators
            .lock()
            .map_err(|_| CatalogError::InvalidSource)?
            .get(&key)
            .cloned()
        {
            return Ok(Some(locator));
        }
        let Some(reader) = &self.package_reader else {
            return Ok(None);
        };
        let Ok(Some(locator)) = reader.canonical_workflow_locator(package, workflow) else {
            return Ok(None);
        };
        if !locator.is_absolute()
            || locator.to_str().is_none_or(|path| path.contains('\0'))
            || !normalized_location(&locator)
                .is_ok_and(|normalized| normalized.as_os_str() == locator.as_os_str())
        {
            return Ok(None);
        }
        Ok(Some(locator))
    }

    pub(crate) fn resolve_id_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        workflow_id: &str,
        origin_id: Option<&str>,
    ) -> Result<CatalogEntry, CatalogError> {
        let entries: Vec<_> = self
            .compact_list_locked(session)?
            .into_iter()
            .filter(|entry| {
                entry.workflow_id == workflow_id && (origin_id.is_none() || entry.origin_known)
            })
            .collect();
        // An unknown origin at the best rank makes that rank ambiguous. Surface
        // the unavailable entry before comparing any origin IDs. Deactivation
        // does not lower the best rank.
        let best = entries.iter().map(|entry| entry.candidate.rank).min();
        if origin_id.is_none()
            && let Some(unknown) = entries
                .iter()
                .find(|entry| Some(entry.candidate.rank) == best && !entry.origin_known)
        {
            return Ok(unknown.clone());
        }
        // Use the same precedence and integrity checks as the name-based resolver.
        let candidates: Vec<_> = entries
            .iter()
            .map(|entry| WorkflowCandidate {
                workflow_name: workflow_id.to_owned(),
                ..entry.candidate.clone()
            })
            .collect();
        let query = WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: workflow_id.to_owned(),
            origin_id: origin_id.map(str::to_owned),
            include_deactivated: false,
        };
        let winner = resolve_workflow(&query, &candidates).map_err(CatalogError::Resolve)?;
        entries
            .into_iter()
            .find(|entry| entry.candidate.origin_id == winner.origin_id)
            .ok_or(CatalogError::InvalidSource)
    }

    /// Visit the pinned installation and its exact workflow directory while the
    /// package adapter holds its verification lock.
    pub(crate) fn with_verified_package_workflow<T>(
        &self,
        entry: &CatalogEntry,
        visit: impl FnOnce(&Root, &Root) -> T,
    ) -> Result<T, CatalogError> {
        let location = entry.package.as_ref().ok_or(CatalogError::InvalidSource)?;
        let package = self
            .packages
            .get(location.package_index)
            .ok_or(CatalogError::InvalidSource)?;
        let workflow = package
            .manifest
            .workflows
            .get(location.workflow_index)
            .ok_or(CatalogError::InvalidSource)?;
        if entry.source != CatalogSource::Package
            || entry.scope != package.scope
            || entry.candidate.workflow_name != package.manifest.name
            || entry.workflow_id != workflow.id
        {
            return Err(CatalogError::InvalidSource);
        }
        if entry.candidate.integrity != IntegrityStatus::Verified
            || package.manifest.integrity != IntegrityStatus::Verified
        {
            return Err(CatalogError::Resolve(ResolveError::DigestMismatch));
        }
        let relative = workflow.path.to_str().ok_or(CatalogError::InvalidSource)?;
        let reader = self
            .package_reader
            .as_ref()
            .ok_or(CatalogError::UnsupportedPackageClosure)?;
        let mut visit_once = Some(visit);
        let mut output = None;
        reader.with_verified_installation(package, &workflow.id, &mut |installation| {
            let visit = visit_once.take().ok_or_else(|| {
                output = None;
                CatalogError::InvalidSource
            })?;
            let check_installation = || {
                if installation.identity() != location.identity
                    || Root::open(&package.root, true, None)?.identity() != location.identity
                {
                    return Err(CatalogError::InvalidSource);
                }
                Ok(())
            };
            check_installation()?;
            let directory = installation.open_dir(relative)?;
            if directory.identity() != entry.identity || directory.stable_path()? != entry.locator {
                return Err(CatalogError::InvalidSource);
            }
            let value = visit(installation, &directory);
            check_installation()?;
            if installation.open_dir(relative)?.identity() != entry.identity {
                return Err(CatalogError::InvalidSource);
            }
            output = Some(value);
            Ok(())
        })?;
        output.ok_or(CatalogError::InvalidSource)
    }

    pub(crate) fn compact_data(
        &self,
        entry: &CatalogEntry,
        mut protect: impl FnMut(&Root) -> Result<(), crate::compact::CompactStorageError>,
    ) -> Result<(Vec<u8>, String, bool), crate::compact::CompactStorageError> {
        use crate::compact::CompactStorageError;
        let (definition, revision) = if entry.source == CatalogSource::Package {
            match self.with_verified_package_workflow(entry, |installation, workflow| {
                protect(installation)?;
                compact_bundle_data(entry, workflow)
            }) {
                Ok(result) => result?,
                Err(CatalogError::UnsupportedPackageClosure) => {
                    return Err(CompactStorageError::UnsupportedPackageClosure);
                }
                Err(error) => return Err(error.into()),
            }
        } else {
            let root = Root::open(&entry.locator, true, None)?;
            if root.identity() != entry.identity {
                return Err(CompactStorageError::InvalidClosure);
            }
            protect(&root)?;
            compact_bundle_data(entry, &root)?
        };
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let active = activation
            .is_active(&OriginId(entry.candidate.origin_id.clone()))
            .map_err(CatalogError::from)?;
        Ok((definition, revision, active))
    }
    /// Read selected definition through a freshly pinned, no-follow directory.
    pub fn fetch(&self, query: &WorkflowQuery) -> Result<(CatalogEntry, Vec<u8>), CatalogError> {
        let session = self.optional_session()?;
        self.fetch_locked(session.as_ref(), query)
    }
    pub(crate) fn fetch_locked(
        &self,
        session: Option<&CatalogSession<'_>>,
        query: &WorkflowQuery,
    ) -> Result<(CatalogEntry, Vec<u8>), CatalogError> {
        let entry = self.resolve_locked(session, query)?;
        if entry.mutable {
            let session = session.ok_or(CatalogError::InvalidSource)?;
            let activation = ActivationStore::new(self.home.join("workflow-state"));
            if !query.include_deactivated
                && !activation.is_active(&OriginId(entry.candidate.origin_id.clone()))?
            {
                return Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated));
            }
            let bundle =
                self.registry
                    .open_locked(session, Some(&entry.workflow_id), None, &|id| {
                        activation
                            .is_active(&OriginId(self.registry.origin(id)))
                            .unwrap_or(false)
                    })?;
            if bundle.origin_id != entry.candidate.origin_id {
                return Err(CatalogError::InvalidSource);
            }
            let pinned = bundle
                .bundle
                .pinned_execution
                .as_ref()
                .ok_or(CatalogError::InvalidSource)?;
            let bytes = pinned
                .open_dir(&entry.workflow_id)?
                .read_file("workflow.json", 16 * 1024 * 1024)?;
            return Ok((entry, bytes));
        }
        let root = Root::open(&entry.locator, true, None)?;
        if root.identity() != entry.identity {
            return Err(CatalogError::InvalidSource);
        }
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        if !query.include_deactivated
            && !activation.is_active(&OriginId(entry.candidate.origin_id.clone()))?
        {
            return Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated));
        }
        let bytes = if let Some(location) = &entry.package {
            self.package_reader
                .as_ref()
                .ok_or(CatalogError::InvalidSource)?
                .read_verified(&self.packages[location.package_index], &entry.workflow_id)?
        } else {
            root.read_file("workflow.json", 16 * 1024 * 1024)?
        };
        let workflow: AuthoredWorkflow = serde_json::from_slice(&bytes)?;
        if workflow.id.as_str() != entry.workflow_id {
            return Err(CatalogError::InvalidSource);
        }
        Ok((entry, bytes))
    }
}
fn compact_bundle_data(
    entry: &CatalogEntry,
    root: &Root,
) -> Result<(Vec<u8>, String), crate::compact::CompactStorageError> {
    use crate::compact::CompactStorageError;
    if root.identity() != entry.identity {
        return Err(CompactStorageError::InvalidClosure);
    }
    let definition = root.read_file("workflow.json", 16 * 1024 * 1024)?;
    let workflow: AuthoredWorkflow = serde_json::from_slice(&definition)?;
    if workflow.id.as_str() != entry.workflow_id {
        return Err(CatalogError::InvalidSource.into());
    }
    let revision =
        crate::compact::pinned_closure_revision(root, &entry.locator, Some(&definition))?;
    Ok((definition, revision))
}

fn candidate_directory(
    root: &Root,
    name: &str,
) -> Result<Option<(Root, AuthoredWorkflow)>, CatalogError> {
    match root.stat_at(name)?.info.kind {
        FileKind::Regular => return Ok(None),
        FileKind::Directory => {}
        FileKind::Symlink => return Err(FsafeError::Symlink.into()),
        FileKind::Special => return Err(FsafeError::SpecialFile.into()),
    }
    let directory = root.open_dir(name)?;
    let bytes = match directory.read_file("workflow.json", 16 * 1024 * 1024) {
        Ok(bytes) => bytes,
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            return Ok(None);
        }
        Err(error) => return Err(error.into()),
    };
    match serde_json::from_slice(&bytes) {
        Ok(workflow) => Ok(Some((directory, workflow))),
        Err(_) => Ok(None),
    }
}
fn make_entry(
    name: String,
    id: String,
    scope: CatalogScope,
    source: CatalogSource,
    locator: PathBuf,
    integrity: IntegrityStatus,
    activation: &ActivationStore,
) -> Result<CatalogEntry, CatalogError> {
    let identity = Root::open(&locator, true, None)?.identity();
    make_entry_with_identity(
        name,
        id,
        scope,
        source,
        (locator, identity),
        integrity,
        activation,
    )
}

fn make_unavailable_package_entry(
    package: &CatalogPackage,
    id: String,
    locator: PathBuf,
    activation: &ActivationStore,
) -> Result<CatalogEntry, CatalogError> {
    make_entry_with_identity(
        package.manifest.name.clone(),
        id,
        package.scope,
        CatalogSource::Package,
        (locator, noko_fsafe::Identity { dev: 0, ino: 0 }),
        package.manifest.integrity,
        activation,
    )
}

fn make_entry_with_identity(
    name: String,
    id: String,
    scope: CatalogScope,
    source: CatalogSource,
    (locator, identity): (PathBuf, noko_fsafe::Identity),
    integrity: IntegrityStatus,
    activation: &ActivationStore,
) -> Result<CatalogEntry, CatalogError> {
    let scope_name = match scope {
        CatalogScope::Project => "project",
        CatalogScope::User => "user",
    };
    let (kind, provenance, rank) = match (scope, source) {
        (CatalogScope::Project, CatalogSource::Authored) => {
            ("workflow", "immutable", WorkflowRank::ProjectAuthored)
        }
        (CatalogScope::User, CatalogSource::Authored) => {
            ("workflow", "immutable", WorkflowRank::UserAuthored)
        }
        (CatalogScope::Project, CatalogSource::Package) => {
            ("package", "immutable", WorkflowRank::ProjectPackage)
        }
        (CatalogScope::User, CatalogSource::Package) => {
            ("package", "immutable", WorkflowRank::UserPackage)
        }
        (_, CatalogSource::Direct) => ("workflow", "immutable", WorkflowRank::Direct),
        (CatalogScope::User, CatalogSource::Mutable) => {
            ("workflow", "mutable", WorkflowRank::UserMutable)
        }
        _ => return Err(CatalogError::InvalidSource),
    };
    let origin = OriginId::derive(
        scope_name,
        kind,
        provenance,
        &name,
        &id,
        locator.to_str().ok_or(CatalogError::InvalidSource)?,
    );
    let active = activation.is_active(&origin)?;
    Ok(CatalogEntry {
        candidate: WorkflowCandidate {
            origin_id: origin.0,
            workflow_name: name,
            rank,
            active,
            integrity,
        },
        workflow_id: id,
        scope,
        source,
        mutable: source == CatalogSource::Mutable,
        locator,
        identity,
        package: None,
        unavailable: false,
        origin_known: true,
    })
}

fn normalized_location(path: &Path) -> Result<PathBuf, CatalogError> {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::RootDir | Component::Normal(_) => normalized.push(component.as_os_str()),
            Component::CurDir => {}
            _ => return Err(CatalogError::InvalidSource),
        }
    }
    if normalized.is_relative() {
        normalized = std::env::current_dir()
            .map_err(|_| CatalogError::InvalidSource)?
            .join(normalized);
    }
    Ok(normalized)
}

fn missing_location(path: &Path) -> Result<PathBuf, CatalogError> {
    let normalized = normalized_location(path)?;
    let mut ancestor = normalized.as_path();
    let mut missing = Vec::new();
    loop {
        match Root::open(ancestor, true, None) {
            Ok(root) => {
                let mut result = root.stable_path()?;
                for component in missing.iter().rev() {
                    result.push(component);
                }
                return Ok(result);
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                missing.push(
                    ancestor
                        .file_name()
                        .ok_or(CatalogError::InvalidSource)?
                        .to_os_string(),
                );
                ancestor = ancestor.parent().ok_or(CatalogError::InvalidSource)?;
            }
            Err(error) => return Err(error.into()),
        }
    }
}
