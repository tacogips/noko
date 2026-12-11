//! Installed user packages as parents of derived (object-form `extends`) workflows.
use noko_pkg::{installed::InstalledReader, runner::ExternalResolver};
use noko_registry::{
    bundle::{
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{BundleError, BundleSource},
    },
    catalog::{Catalog, CatalogError},
    mutable::{MutableRegistry, PinnedExecutionRoot},
};
use noko_workflow::model::WorkflowId;
use std::{
    path::Path,
    sync::{Arc, Mutex},
};

/// Let `catalog` find derived parents in the user's installed packages.
///
/// User packages and their trusted lockfile both live beside `app_root`, in the
/// user scope root, so the working directory does not matter.
pub(crate) fn with_installed_parents(
    catalog: Catalog,
    app_root: &Path,
    working_dir: &Path,
) -> Catalog {
    // Cross-workflow callees may also come from the project's own packages.
    let project_root = working_dir
        .canonicalize()
        .unwrap_or_else(|_| working_dir.to_owned());
    let catalog = catalog.with_project_packages(Arc::new(InstalledReader::new(
        project_root.join(".noko").join("packages"),
        project_root,
    )));
    let Some(user_root) = app_root.parent() else {
        return catalog;
    };
    let canonical = |path: &Path| path.canonicalize().unwrap_or_else(|_| path.to_owned());
    catalog.with_parent_packages(Arc::new(InstalledReader::new(
        canonical(&user_root.join("packages")),
        canonical(user_root),
    )))
}

/// Resolves what package execution and publication read outside the package:
/// parents by the derived-workflow rule, and the workflows a `nodeRef` names
/// from the catalog or the user's installed packages, as Riela does.
pub(crate) struct InstalledParentResolver {
    catalog: Catalog,
    pinned: Mutex<Vec<Arc<PinnedExecutionRoot>>>,
}

impl InstalledParentResolver {
    pub(crate) fn new(app_root: &Path, working_dir: &Path) -> Self {
        let home = app_root.join("workflows");
        let registry = MutableRegistry::new(home.join("temporary-workflows"), app_root.join("tmp"));
        let catalog = Catalog::new(working_dir.to_owned(), home, registry);
        Self {
            catalog: with_installed_parents(catalog, app_root, working_dir),
            pinned: Mutex::default(),
        }
    }

    fn retain(&self, lease: Option<Arc<PinnedExecutionRoot>>) -> Result<(), NodeRefError> {
        if let Some(lease) = lease {
            self.pinned.lock().map_err(|_| unauthorized())?.push(lease);
        }
        Ok(())
    }

    fn shared<T>(
        &self,
        read: impl FnOnce(&dyn SharedNodeSource) -> Result<T, NodeRefError>,
    ) -> Result<T, NodeRefError> {
        let (value, lease) = self
            .catalog
            .with_shared_nodes(read)
            .map_err(|error| NodeRefError::Source(error.to_string()))?;
        self.retain(lease)?;
        value
    }
}

fn unauthorized() -> NodeRefError {
    NodeRefError::Source("external workflow not authorized".into())
}

impl SharedNodeSource for InstalledParentResolver {
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
        self.shared(|source| source.check_activation(workflow_id))
    }
    fn load_node(
        &self,
        workflow_id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, NodeRefError> {
        self.shared(|source| source.load_node(workflow_id, node_id))
    }
    fn load_materialized_node(
        &self,
        workflow_id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, NodeRefError> {
        self.shared(|source| source.load_materialized_node(workflow_id, node_id))
    }
    fn materialize_node(
        &self,
        workflow_id: &str,
        node: serde_json::Value,
    ) -> Result<serde_json::Value, NodeRefError> {
        self.shared(|source| source.materialize_node(workflow_id, node))
    }
}

impl ExternalResolver for InstalledParentResolver {
    fn parent(&self, workflow_id: &str) -> Result<BundleSource, BundleError> {
        let id = WorkflowId::new(workflow_id).map_err(|_| BundleError::Shared(unauthorized()))?;
        let parent = self
            .catalog
            .open_derived_parent(None, &id)
            .map_err(|error| match error {
                CatalogError::Bundle(error) => error,
                other => BundleError::Shared(NodeRefError::Source(other.to_string())),
            })?;
        self.retain(parent.pinned_execution)
            .map_err(BundleError::Shared)?;
        Ok(parent.source)
    }
}
