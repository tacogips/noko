//! Locked catalog resolution for execution bundles.
use super::parent::ParentLookup;
use super::*;
use crate::bundle::{
    noderef::{NodeRefError, SharedNodeSource},
    resolved::{
        BundleError, BundleSource, ResolvedBundle, load_bundle, load_pinned_bundle,
        materialize_payload,
    },
};
use crate::mutable::PinnedExecutionRoot;
use noko_workflow::model::{AuthoredWorkflow, NodeKind, WorkflowId};
use serde_json::Value;
use std::{
    cell::{Cell, RefCell},
    sync::Arc,
};

pub(super) const LIMIT: u64 = 16 * 1024 * 1024;

pub(super) struct Shared<'a, 's> {
    pub(super) catalog: &'a Catalog,
    pub(super) session: Option<&'a CatalogSession<'s>>,
    pub(super) snapshot: Option<&'a crate::mutable::PinnedExecutionRoot>,
    pub(super) packages: &'a RefCell<Vec<Arc<PinnedExecutionRoot>>>,
    /// Set once this load has taken a parent from the installed packages, whose
    /// node references may then name other installed workflows.
    pub(super) installed_parent_used: Cell<bool>,
    /// Set when a dependency was refused because its winning source is inactive.
    pub(super) deactivated: Cell<bool>,
}
impl Shared<'_, '_> {
    /// Resolve a dependency with catalog precedence, remembering deactivation so
    /// it survives the string-only bundle error boundary.
    fn resolve_dependency(&self, workflow_id: &str) -> Result<CatalogEntry, CatalogError> {
        let resolved = self
            .catalog
            .resolve_id_locked(self.session, workflow_id, None);
        if matches!(
            resolved,
            Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated))
        ) {
            self.deactivated.set(true);
        }
        resolved
    }
    fn with_root<T>(
        &self,
        workflow_id: &str,
        f: impl FnOnce(&Root) -> Result<T, NodeRefError>,
    ) -> Result<T, NodeRefError> {
        let unavailable = || NodeRefError::Source("shared workflow unavailable".into());
        let entry = match self.shared_entry(workflow_id)? {
            SharedEntry::Catalog(entry) => entry,
            SharedEntry::Installed(catalog, entry) => {
                let root = self
                    .installed_root(&catalog, &entry)
                    .map_err(|_| unavailable())?;
                return f(&root);
            }
        };
        if entry.mutable {
            let snapshot = self
                .snapshot
                .ok_or_else(|| NodeRefError::Source("shared snapshot unavailable".into()))?;
            let root = snapshot
                .open_dir(workflow_id)
                .map_err(|_| NodeRefError::Source("shared workflow unavailable".into()))?;
            f(&root)
        } else if entry.package.is_some() {
            let root = self
                .package_root(&entry)
                .map_err(|_| NodeRefError::Source("shared workflow unavailable".into()))?;
            f(&root)
        } else {
            let root = Root::open(&entry.locator, true, None)
                .map_err(|_| NodeRefError::Source("shared workflow unavailable".into()))?;
            if root.identity() != entry.identity {
                return Err(NodeRefError::Source("shared workflow changed".into()));
            }
            f(&root)
        }
    }
    /// The main catalog decides every ID it has an entry for. Only an ID it
    /// does not know at all may come from the installed packages.
    fn shared_entry(&self, workflow_id: &str) -> Result<SharedEntry, NodeRefError> {
        let unavailable = || NodeRefError::Source("shared workflow unavailable".into());
        match self.resolve_dependency(workflow_id) {
            Ok(entry) => Ok(SharedEntry::Catalog(Box::new(entry))),
            Err(CatalogError::Resolve(ResolveError::NotFound))
                if self.installed_parent_used.get() =>
            {
                let (catalog, entry) = self
                    .installed_entry(workflow_id)
                    .map_err(|_| unavailable())?
                    .ok_or_else(unavailable)?;
                Ok(SharedEntry::Installed(Box::new(catalog), Box::new(entry)))
            }
            Err(_) => Err(unavailable()),
        }
    }
    pub(super) fn package_root(&self, entry: &CatalogEntry) -> Result<Root, CatalogError> {
        let scratch = self.catalog.capture_directory();
        let capture = self
            .catalog
            .with_verified_package_workflow(entry, |_, root| {
                PinnedExecutionRoot::capture_verified(root, &scratch)
            })??;
        let root = capture.capture_root()?;
        self.packages.borrow_mut().push(capture);
        Ok(root)
    }
}
enum SharedEntry {
    Catalog(Box<CatalogEntry>),
    /// An entry of the temporary installed-package catalog that holds it.
    Installed(Box<Catalog>, Box<CatalogEntry>),
}
impl SharedNodeSource for Shared<'_, '_> {
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
        self.shared_entry(workflow_id).map(|_| ())
    }
    fn load_node(&self, workflow_id: &str, node_id: &str) -> Result<Value, NodeRefError> {
        self.with_root(workflow_id, |root| {
            let fail = || NodeRefError::Source("shared node unavailable".into());
            let bytes = root.read_file("workflow.json", LIMIT).map_err(|_| fail())?;
            let workflow: AuthoredWorkflow = serde_json::from_slice(&bytes).map_err(|_| fail())?;
            if workflow.id.as_str() != workflow_id {
                return Err(fail());
            }
            let node = workflow
                .node_registry
                .iter()
                .chain(&workflow.nodes)
                .find(|node| node.id.as_str() == node_id)
                .ok_or_else(fail)?;
            if let NodeKind::Registry(reference) = &node.kind {
                if reference.node_file.is_some() && reference.node_ref.is_some() {
                    return Err(fail());
                }
                if let Some(file) = &reference.node_file {
                    return serde_json::from_slice(
                        &root.read_file(file, LIMIT).map_err(|_| fail())?,
                    )
                    .map_err(|_| fail());
                }
                serde_json::to_value(reference).map_err(|_| fail())
            } else {
                serde_json::to_value(&node.kind).map_err(|_| fail())
            }
        })
    }
    fn load_materialized_node(
        &self,
        workflow_id: &str,
        node_id: &str,
    ) -> Result<Value, NodeRefError> {
        self.with_root(workflow_id, |root| {
            let fail = || NodeRefError::Source("shared node unavailable".into());
            let bytes = root.read_file("workflow.json", LIMIT).map_err(|_| fail())?;
            let workflow: AuthoredWorkflow = serde_json::from_slice(&bytes).map_err(|_| fail())?;
            if workflow.id.as_str() != workflow_id {
                return Err(fail());
            }
            let node = workflow
                .node_registry
                .iter()
                .chain(&workflow.nodes)
                .find(|node| node.id.as_str() == node_id)
                .ok_or_else(fail)?;
            let mut value = if let NodeKind::Registry(reference) = &node.kind {
                if reference.node_file.is_some() && reference.node_ref.is_some() {
                    return Err(fail());
                }
                if let Some(file) = &reference.node_file {
                    serde_json::from_slice(&root.read_file(file, LIMIT).map_err(|_| fail())?)
                        .map_err(|_| fail())?
                } else {
                    serde_json::to_value(reference).map_err(|_| fail())?
                }
            } else {
                serde_json::to_value(&node.kind).map_err(|_| fail())?
            };
            materialize_against(root, &mut value)?;
            Ok(value)
        })
    }
}

/// Inline the assets of `node` from the workflow directory that owns them.
fn materialize_against(root: &Root, node: &mut Value) -> Result<(), NodeRefError> {
    let fail = || NodeRefError::Source("shared node unavailable".into());
    let path = root.stable_path().map_err(|_| fail())?;
    let copy = Root::open(&path, true, None).map_err(|_| fail())?;
    if copy.identity() != root.identity() {
        return Err(fail());
    }
    let source = BundleSource::opened(copy).map_err(|_| fail())?;
    materialize_payload(node, &source, LIMIT).map_err(|_| fail())?;
    Ok(())
}

/// [`Shared`] for a caller that reads a node and materializes it separately.
struct SharedNodes<'a, 's>(Shared<'a, 's>);
impl SharedNodeSource for SharedNodes<'_, '_> {
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
        self.0.check_activation(workflow_id)
    }
    fn load_node(&self, workflow_id: &str, node_id: &str) -> Result<Value, NodeRefError> {
        self.0.load_node(workflow_id, node_id)
    }
    // One capture: reading and materializing separately would open two.
    fn load_materialized_node(
        &self,
        workflow_id: &str,
        node_id: &str,
    ) -> Result<Value, NodeRefError> {
        self.0.load_materialized_node(workflow_id, node_id)
    }
    fn materialize_node(&self, workflow_id: &str, mut node: Value) -> Result<Value, NodeRefError> {
        self.0.with_root(workflow_id, |root| {
            materialize_against(root, &mut node)?;
            Ok(node)
        })
    }
}

impl Catalog {
    /// Scratch space for package snapshots. Resolution is read-only with respect
    /// to the workflow home, so it never captures into or creates that tree.
    pub(super) fn capture_directory(&self) -> PathBuf {
        // Compare resolved paths so a symlink alias cannot lead into the home,
        // and capture through the resolved path that was checked.
        let outside_home = |scratch: &PathBuf| match std::fs::canonicalize(&self.home) {
            Ok(home) => !scratch.starts_with(home),
            // A home that does not exist cannot contain the directory.
            Err(error) => error.kind() == std::io::ErrorKind::NotFound,
        };
        std::fs::canonicalize(self.registry.temporary_directory())
            .ok()
            .filter(|scratch| scratch.is_dir() && outside_home(scratch))
            .unwrap_or_else(std::env::temp_dir)
    }

    /// Give `visit` the source of workflows that a `nodeRef` may name outside
    /// its own bundle: the catalog, then the user's installed packages. Retain
    /// the returned lease while anything read through it is in use.
    ///
    /// This takes the catalog session, so it must not be called while one is held.
    pub fn with_shared_nodes<T>(
        &self,
        visit: impl FnOnce(&dyn SharedNodeSource) -> T,
    ) -> Result<(T, Option<Arc<PinnedExecutionRoot>>), CatalogError> {
        let session = self.optional_session()?;
        let snapshot = match session.as_ref() {
            Some(session) => Some(self.registry.snapshot_locked(session)?.0),
            None => None,
        };
        let packages = RefCell::new(Vec::new());
        let shared = SharedNodes(Shared {
            catalog: self,
            session: session.as_ref(),
            snapshot: snapshot.as_deref(),
            packages: &packages,
            installed_parent_used: Cell::new(true),
            deactivated: Cell::new(false),
        });
        let value = visit(&shared);
        let mut retained = snapshot.into_iter().collect::<Vec<_>>();
        retained.extend(packages.into_inner());
        Ok((value, PinnedExecutionRoot::retain_all(retained)))
    }

    /// Reopen a mutable source only when its admitted identity is still exact and active.
    pub fn open_pinned_definition(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
    ) -> Result<crate::definition::document::Document, CatalogError> {
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let bundle = self.registry.open_pinned_for_execution(
            &pin.origin_id,
            &pin.mutable_registry_digest,
            &pin.definition_revision,
            &|id| {
                activation
                    .is_active(&OriginId(id.to_owned()))
                    .unwrap_or(false)
            },
        )?;
        crate::definition::document::Document::from_bundle(&bundle.bundle)
            .map_err(|_| CatalogError::InvalidSource)
    }
    /// Load an authorized catalog selection while holding the catalog session.
    pub fn load_resolved(
        &self,
        query: &WorkflowQuery,
    ) -> Result<(CatalogEntry, ResolvedBundle), CatalogError> {
        let session = self.optional_session()?;
        let entry = self.resolve_locked(session.as_ref(), query)?;
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        if !query.include_deactivated
            && !activation.is_active(&OriginId(entry.candidate.origin_id.clone()))?
        {
            return Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated));
        }
        let (snapshot, registry_digest) = match session.as_ref() {
            Some(session) => {
                let (snapshot, digest) = self.registry.snapshot_locked(session)?;
                (Some(snapshot), Some(digest))
            }
            None => (None, None),
        };
        let expected =
            WorkflowId::new(&entry.workflow_id).map_err(|_| CatalogError::InvalidSource)?;
        let packages = RefCell::new(Vec::new());
        let shared = Shared {
            catalog: self,
            session: session.as_ref(),
            snapshot: snapshot.as_deref(),
            packages: &packages,
            installed_parent_used: Cell::new(false),
            deactivated: Cell::new(false),
        };
        let load = |source: BundleSource, manifest| {
            let mut lookup = ParentLookup::new(&entry, source.is_derived(LIMIT));
            let parent = |id: &WorkflowId| shared.parent_source(&mut lookup, id);
            if entry.mutable {
                load_pinned_bundle(source, Some(&expected), LIMIT, &shared, parent)
            } else {
                load_bundle(source, Some(&expected), manifest, LIMIT, &shared, parent)
            }
        };
        // A refused dependency is reported as deactivation, not as a load error.
        let classify = |error: BundleError| {
            if shared.deactivated.get() {
                CatalogError::Resolve(ResolveError::WorkflowDeactivated)
            } else {
                CatalogError::from(error)
            }
        };
        let mut bundle = if entry.mutable {
            let root = snapshot
                .as_deref()
                .ok_or(CatalogError::InvalidSource)?
                .open_dir(&entry.workflow_id)?;
            load(BundleSource::opened(root).map_err(BundleError::from)?, None).map_err(classify)?
        } else if let Some(location) = &entry.package {
            let package = &self.packages[location.package_index];
            let root = shared.package_root(&entry)?;
            load(
                BundleSource::opened(root).map_err(BundleError::from)?,
                Some(package.manifest.clone()),
            )
            .map_err(classify)?
        } else {
            let root = Root::open(&entry.locator, true, None)?;
            if root.identity() != entry.identity {
                return Err(CatalogError::InvalidSource);
            }
            load(BundleSource::opened(root).map_err(BundleError::from)?, None).map_err(classify)?
        };
        if entry.mutable || entry.package.is_some() {
            bundle.configured_workflow_directory = entry.locator.clone();
        }
        if entry.mutable {
            use std::fmt::Write;
            let root = snapshot
                .as_ref()
                .ok_or(CatalogError::InvalidSource)?
                .open_dir(&entry.workflow_id)?;
            let raw = root.read_file("workflow.json", LIMIT)?;
            let digest = ring::digest::digest(&ring::digest::SHA256, &raw);
            let mut revision = String::with_capacity(64);
            for byte in digest.as_ref() {
                let _ = write!(revision, "{byte:02x}");
            }
            bundle.source_pin = Some(noko_workflow::model::WorkflowSourcePin {
                origin_id: entry.candidate.origin_id.clone(),
                mutable_registry_digest: registry_digest.ok_or(CatalogError::InvalidSource)?,
                definition_revision: revision,
            });
        }
        let mut retained = snapshot.into_iter().collect::<Vec<_>>();
        retained.extend(packages.into_inner());
        bundle.pinned_execution = PinnedExecutionRoot::retain_all(retained);
        Ok((entry, bundle))
    }
}
