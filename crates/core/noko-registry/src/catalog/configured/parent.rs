//! Where a workflow's parent may come from, and how it is opened.
//!
//! Riela resolves the parent of any derived (object-form `extends`) workflow in
//! the user scope, whatever the child's scope or source. An explicitly selected
//! direct definition first uses the sibling directory named for the parent,
//! which is the rule for `--workflow-definition-dir`. String-form `extends`
//! keeps its catalog-wide lookup until its linear chain reaches a derived
//! workflow, whose own restriction then applies to every later ancestor.
use super::{
    Catalog, CatalogEntry, CatalogError, CatalogPackage, CatalogScope, CatalogSource,
    PackageReader, WorkflowQuery, WorkflowScope, resolved::Shared, select::select_by_id,
};
use crate::{
    activation::{ActivationStore, OriginId},
    bundle::{
        noderef::NodeRefError,
        resolved::{BundleError, BundleSource, ResolvedBundle},
    },
    mutable::PinnedExecutionRoot,
};
use noko_fsafe::{FsafeError, Root};
use noko_workflow::model::WorkflowId;
use std::{
    cell::{Cell, RefCell},
    path::{Path, PathBuf},
    sync::Arc,
};

/// Installed packages that may supply the parent of a derived workflow.
///
/// They are never listed and never answer a name or ID query. They are read
/// only when the user scope of the catalog itself cannot supply the parent.
pub trait ParentPackages: PackageReader {
    /// The installed packages that can currently be inspected.
    fn installed(&self) -> Vec<CatalogPackage>;
}

/// A derived workflow's parent, with whatever keeps it readable.
pub struct DerivedParent {
    pub source: BundleSource,
    /// Retain while the parent, or a bundle built from it, is in use.
    pub pinned_execution: Option<Arc<PinnedExecutionRoot>>,
    /// Whether the parent is a direct definition's sibling directory. When it
    /// is not, later ancestors must be opened without a sibling root.
    pub from_sibling: bool,
}

pub(super) struct ParentLookup {
    scope: Option<CatalogScope>,
    siblings: Option<PathBuf>,
}

impl ParentLookup {
    pub(super) fn new(entry: &CatalogEntry, derived: bool) -> Self {
        if !derived {
            return Self {
                scope: None,
                siblings: None,
            };
        }
        let siblings = (entry.source == CatalogSource::Direct)
            .then(|| entry.locator.parent().map(PathBuf::from))
            .flatten();
        Self::derived_child(siblings)
    }

    /// The lookup for the parent of a derived workflow.
    fn derived_child(siblings: Option<PathBuf>) -> Self {
        Self {
            scope: Some(CatalogScope::User),
            siblings,
        }
    }

    /// Apply a derived parent's own restriction to its ancestors.
    fn restrict(&mut self, source: &BundleSource) {
        if source.is_derived(super::resolved::LIMIT) {
            self.scope = Some(CatalogScope::User);
        }
    }

    /// Open a direct definition's sibling parent, if there is one. Once a
    /// parent comes from the catalog, later ancestors do too.
    fn sibling(&mut self, id: &WorkflowId) -> Result<Option<BundleSource>, BundleError> {
        let Some(siblings) = &self.siblings else {
            return Ok(None);
        };
        let unavailable = || unavailable("sibling parent unavailable");
        if !noko_fsafe::valid_component(id.as_str().as_bytes()) {
            return Err(unavailable());
        }
        let found = Root::open(&siblings.join(id.as_str()), true, None).and_then(|root| {
            root.stat_at("workflow.json")?;
            Ok(root)
        });
        match found {
            Ok(root) => Ok(Some(BundleSource::opened(root)?)),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                self.siblings = None;
                Ok(None)
            }
            Err(_) => Err(unavailable()),
        }
    }
}

fn unavailable(reason: &str) -> BundleError {
    BundleError::Shared(NodeRefError::Source(reason.into()))
}

impl Shared<'_, '_> {
    /// Open the parent that `lookup` permits, under the held catalog session.
    pub(super) fn parent_source(
        &self,
        lookup: &mut ParentLookup,
        id: &WorkflowId,
    ) -> Result<BundleSource, BundleError> {
        let source = match lookup.sibling(id)? {
            Some(sibling) => sibling,
            None => self.catalog_parent(lookup.scope, id)?,
        };
        lookup.restrict(&source);
        Ok(source)
    }

    fn catalog_parent(
        &self,
        scope: Option<CatalogScope>,
        id: &WorkflowId,
    ) -> Result<BundleSource, BundleError> {
        let fail = || unavailable("parent unavailable");
        let entries = self
            .catalog
            .entries_by_id(self.session, id.as_str(), None, scope)
            .map_err(|_| fail())?;
        // Riela's user order is authored, then installed packages, then mutable.
        if scope == Some(CatalogScope::User)
            && entries
                .iter()
                .filter(|entry| entry.candidate.active)
                .all(|entry| entry.mutable)
            && let Some(source) = self.installed_parent(id)?
        {
            self.installed_parent_used.set(true);
            return Ok(source);
        }
        let parent =
            select_by_id(entries, id.as_str(), None, scope.is_some()).map_err(|error| {
                if matches!(
                    error,
                    CatalogError::Resolve(crate::catalog::ResolveError::WorkflowDeactivated)
                ) {
                    self.deactivated.set(true);
                }
                fail()
            })?;
        self.require_active(&parent)?;
        if parent.mutable {
            let snapshot = self
                .snapshot
                .ok_or_else(|| unavailable("parent snapshot unavailable"))?;
            let root = snapshot.open_dir(id.as_str()).map_err(|_| fail())?;
            return BundleSource::opened(root).map_err(BundleError::from);
        }
        if parent.package.is_some() {
            let root = self.package_root(&parent).map_err(|_| fail())?;
            return BundleSource::opened(root).map_err(BundleError::from);
        }
        let root = Root::open(&parent.locator, true, None).map_err(|_| fail())?;
        if root.identity() != parent.identity {
            return Err(unavailable("parent changed"));
        }
        BundleSource::opened(root).map_err(BundleError::from)
    }

    fn require_active(&self, entry: &CatalogEntry) -> Result<(), BundleError> {
        let activation = ActivationStore::new(self.catalog.home.join("workflow-state"));
        if !activation
            .is_active(&OriginId(entry.candidate.origin_id.clone()))
            .unwrap_or(false)
        {
            self.deactivated.set(true);
            return Err(unavailable("parent inactive"));
        }
        Ok(())
    }

    fn installed_parent(&self, id: &WorkflowId) -> Result<Option<BundleSource>, BundleError> {
        let Some((catalog, parent)) = self.installed_entry(id.as_str())? else {
            return Ok(None);
        };
        let root = self.installed_root(&catalog, &parent)?;
        BundleSource::opened(root)
            .map(Some)
            .map_err(BundleError::from)
    }

    /// Select an active workflow among the user's installed parent packages.
    ///
    /// The temporary catalog is read without a session, so the held session is
    /// not nested; only its user-scope package entries are considered.
    pub(super) fn installed_entry(
        &self,
        workflow_id: &str,
    ) -> Result<Option<(Catalog, CatalogEntry)>, BundleError> {
        let Some(installed) = &self.catalog.parent_packages else {
            return Ok(None);
        };
        let fail = || unavailable("installed parent unavailable");
        let packages = installed
            .installed()
            .into_iter()
            .filter(|package| package.scope == CatalogScope::User)
            .collect();
        let reader: Arc<dyn PackageReader> = installed.clone();
        let catalog = Catalog::new(
            self.catalog.project.clone(),
            self.catalog.home.clone(),
            self.catalog.registry.clone(),
        )
        .with_packages(packages)
        .with_package_reader(reader);
        let entries: Vec<_> = catalog
            .entries_by_id(None, workflow_id, None, Some(CatalogScope::User))
            .map_err(|_| fail())?
            .into_iter()
            .filter(|entry| entry.source == CatalogSource::Package)
            .collect();
        if entries.is_empty() {
            return Ok(None);
        }
        let entry = select_by_id(entries, workflow_id, None, true).map_err(|_| fail())?;
        self.require_active(&entry)?;
        Ok(Some((catalog, entry)))
    }

    /// Capture an installed workflow's verified bytes and retain the capture.
    pub(super) fn installed_root(
        &self,
        catalog: &Catalog,
        entry: &CatalogEntry,
    ) -> Result<Root, BundleError> {
        let fail = || unavailable("installed parent unavailable");
        // A home holding only installed packages has no workflow directory yet,
        // and the verified capture is staged beneath it.
        if !catalog.home.exists() {
            noko_fsafe::ensure_private_dir(&catalog.home, &Default::default())
                .map_err(|_| fail())?;
        }
        Shared {
            catalog,
            session: None,
            snapshot: None,
            packages: self.packages,
            installed_parent_used: Cell::new(false),
            deactivated: Cell::new(false),
        }
        .package_root(entry)
        .map_err(|_| fail())
    }
}

impl Catalog {
    /// Supply installed packages that are consulted only for derived parents.
    #[must_use]
    pub fn with_parent_packages(mut self, packages: Arc<dyn ParentPackages>) -> Self {
        self.parent_packages = Some(packages);
        self
    }

    /// Supply the project's installed packages, consulted before the user's for
    /// a cross-workflow callee.
    #[must_use]
    pub fn with_project_packages(mut self, packages: Arc<dyn ParentPackages>) -> Self {
        self.project_packages = Some(packages);
        self
    }

    /// Select a callee the catalog itself does not hold among the installed
    /// packages, project before user as Riela orders them. Returns the catalog
    /// holding those packages with the selected entry; load it from there.
    ///
    /// Two packages of one scope carrying the ID are ambiguous. This takes no
    /// catalog session.
    pub fn installed_callee(
        &self,
        workflow_id: &str,
    ) -> Result<Option<(Catalog, CatalogEntry)>, CatalogError> {
        let scopes = [
            (CatalogScope::Project, &self.project_packages),
            (CatalogScope::User, &self.parent_packages),
        ];
        for (scope, installed) in scopes {
            let Some(installed) = installed else {
                continue;
            };
            let packages = installed
                .installed()
                .into_iter()
                .map(|package| CatalogPackage { scope, ..package })
                .collect();
            let reader: Arc<dyn PackageReader> = installed.clone();
            let mut catalog = Catalog::new(
                self.project.clone(),
                self.home.clone(),
                self.registry.clone(),
            )
            .with_packages(packages)
            .with_package_reader(reader);
            catalog.parent_packages = self.parent_packages.clone();
            catalog.project_packages = self.project_packages.clone();
            let entries: Vec<_> = catalog
                .entries_by_id(None, workflow_id, None, Some(scope))?
                .into_iter()
                .filter(|entry| entry.source == CatalogSource::Package)
                .collect();
            if entries.is_empty() {
                continue;
            }
            let entry = select_by_id(entries, workflow_id, None, false)?;
            let activation = ActivationStore::new(catalog.home.join("workflow-state"));
            if !activation.is_active(&OriginId(entry.candidate.origin_id.clone()))? {
                continue;
            }
            // A home holding only installed packages has no workflow directory
            // yet, and verified captures are staged beneath it.
            if !catalog.home.exists() {
                noko_fsafe::ensure_private_dir(&catalog.home, &Default::default())
                    .map_err(|_| CatalogError::InvalidSource)?;
            }
            return Ok(Some((catalog, entry)));
        }
        Ok(None)
    }

    /// Select a cross-workflow callee in Riela's order: the catalog's authored
    /// workflows and packages (project before user), then installed packages
    /// (project before user), and only then the mutable registry. The catalog is
    /// `None` when this one holds the entry. This takes no catalog session.
    pub fn select_callee(
        &self,
        name: &str,
    ) -> Result<(Option<Catalog>, CatalogEntry), CatalogError> {
        use crate::catalog::ResolveError;
        let own = self.resolve(&WorkflowQuery {
            name: name.to_owned(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        });
        match own {
            Ok(entry) if entry.source != CatalogSource::Mutable => Ok((None, entry)),
            Ok(entry) => Ok(match self.installed_callee(name)? {
                Some((catalog, installed)) => (Some(catalog), installed),
                None => (None, entry),
            }),
            Err(
                missing @ CatalogError::Resolve(
                    ResolveError::NotFound | ResolveError::WorkflowDeactivated,
                ),
            ) => {
                let (catalog, entry) = self.installed_callee(name)?.ok_or(missing)?;
                Ok((Some(catalog), entry))
            }
            Err(error) => Err(error),
        }
    }

    /// Load the callee that [`Catalog::select_callee`] selects.
    pub fn load_callee(&self, name: &str) -> Result<(CatalogEntry, ResolvedBundle), CatalogError> {
        let (installed, entry) = self.select_callee(name)?;
        let query = WorkflowQuery {
            name: entry.candidate.workflow_name,
            scope: WorkflowScope::Auto,
            origin_id: Some(entry.candidate.origin_id),
            include_deactivated: false,
        };
        installed.as_ref().unwrap_or(self).load_resolved(&query)
    }

    /// Open a derived workflow's parent by the same rule as [`Catalog::load_resolved`].
    ///
    /// `sibling_root` is the directory holding a direct definition, and `None`
    /// for every other child. This takes the catalog session, so it must not be
    /// called while one is held.
    pub fn open_derived_parent(
        &self,
        sibling_root: Option<&Path>,
        id: &WorkflowId,
    ) -> Result<DerivedParent, CatalogError> {
        let session = self.optional_session()?;
        let snapshot = match session.as_ref() {
            Some(session) => Some(self.registry.snapshot_locked(session)?.0),
            None => None,
        };
        let packages = RefCell::new(Vec::new());
        let mut lookup = ParentLookup::derived_child(sibling_root.map(Path::to_path_buf));
        let source = Shared {
            catalog: self,
            session: session.as_ref(),
            snapshot: snapshot.as_deref(),
            packages: &packages,
            installed_parent_used: Cell::new(false),
            deactivated: Cell::new(false),
        }
        .parent_source(&mut lookup, id)?;
        let mut retained = snapshot.into_iter().collect::<Vec<_>>();
        retained.extend(packages.into_inner());
        Ok(DerivedParent {
            source,
            pinned_execution: PinnedExecutionRoot::retain_all(retained),
            from_sibling: lookup.siblings.is_some(),
        })
    }
}
