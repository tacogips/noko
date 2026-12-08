//! Locked catalog resolution for execution bundles.
use super::*;
use crate::bundle::{
    noderef::{NodeRefError, SharedNodeSource},
    resolved::{
        BundleError, BundleSource, ResolvedBundle, load_bundle, load_pinned_bundle,
        materialize_payload,
    },
};
use crate::mutable::PinnedExecutionRoot;
use noko_workflow::model::{NodeKind, WorkflowId};
use serde_json::Value;
use std::{
    cell::{Cell, RefCell},
    sync::Arc,
};

const LIMIT: u64 = 16 * 1024 * 1024;

struct Shared<'a, 's> {
    catalog: &'a Catalog,
    session: Option<&'a CatalogSession<'s>>,
    snapshot: Option<&'a crate::mutable::PinnedExecutionRoot>,
    packages: &'a RefCell<Vec<Arc<PinnedExecutionRoot>>>,
    /// Set when a dependency was refused because its winning source is inactive.
    deactivated: Cell<bool>,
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
        let entry = self
            .resolve_dependency(workflow_id)
            .map_err(|_| NodeRefError::Source("shared workflow unavailable".into()))?;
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
    fn package_root(&self, entry: &CatalogEntry) -> Result<Root, CatalogError> {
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
impl SharedNodeSource for Shared<'_, '_> {
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
        self.resolve_dependency(workflow_id)
            .map(|_| ())
            .map_err(|_| NodeRefError::Source("shared workflow unavailable".into()))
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
            let path = root.stable_path().map_err(|_| fail())?;
            let copy = Root::open(&path, true, None).map_err(|_| fail())?;
            if copy.identity() != root.identity() {
                return Err(fail());
            }
            let source = BundleSource::opened(copy).map_err(|_| fail())?;
            materialize_payload(&mut value, &source, LIMIT).map_err(|_| fail())?;
            Ok(value)
        })
    }
}

impl Catalog {
    /// Scratch space for package snapshots. Resolution is read-only with respect
    /// to the workflow home, so it never captures into or creates that tree.
    fn capture_directory(&self) -> PathBuf {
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
            deactivated: Cell::new(false),
        };
        let load = |source: BundleSource, manifest| {
            let parent = |id: &WorkflowId| {
                let parent = shared.resolve_dependency(id.as_str()).map_err(|_| {
                    BundleError::Shared(NodeRefError::Source("parent unavailable".into()))
                })?;
                if !activation
                    .is_active(&OriginId(parent.candidate.origin_id.clone()))
                    .unwrap_or(false)
                {
                    shared.deactivated.set(true);
                    return Err(BundleError::Shared(NodeRefError::Source(
                        "parent inactive".into(),
                    )));
                }
                if parent.mutable {
                    let snapshot = snapshot.as_deref().ok_or_else(|| {
                        BundleError::Shared(NodeRefError::Source(
                            "parent snapshot unavailable".into(),
                        ))
                    })?;
                    return BundleSource::opened(snapshot.open_dir(id.as_str()).map_err(|_| {
                        BundleError::Shared(NodeRefError::Source("parent unavailable".into()))
                    })?)
                    .map_err(BundleError::from);
                }
                if parent.package.is_some() {
                    let root = shared.package_root(&parent).map_err(|_| {
                        BundleError::Shared(NodeRefError::Source("parent unavailable".into()))
                    })?;
                    return BundleSource::opened(root).map_err(BundleError::from);
                }
                let root = Root::open(&parent.locator, true, None).map_err(|_| {
                    BundleError::Shared(NodeRefError::Source("parent unavailable".into()))
                })?;
                if root.identity() != parent.identity {
                    return Err(BundleError::Shared(NodeRefError::Source(
                        "parent changed".into(),
                    )));
                }
                BundleSource::opened(root).map_err(BundleError::from)
            };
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
