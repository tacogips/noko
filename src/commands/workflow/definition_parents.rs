//! Parent and shared-node lookup for definition documents.
use noko_registry::{
    bundle::{
        noderef::NodeRefError,
        resolved::{BundleError, BundleSource, ResolvedBundle},
    },
    catalog::{Catalog, CatalogEntry, CatalogError, CatalogSource, WorkflowQuery, WorkflowScope},
    mutable::PinnedExecutionRoot,
};
use noko_workflow::model::WorkflowId;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

pub(super) struct CatalogShared<'a>(pub(super) &'a Catalog);

fn catalog_bundle(catalog: &Catalog, id: &str) -> Result<ResolvedBundle, NodeRefError> {
    let fail = || NodeRefError::Source("referenced workflow unavailable".into());
    let entries: Vec<_> = catalog
        .list()
        .map_err(|_| fail())?
        .into_iter()
        .filter(|entry| entry.workflow_id == id)
        .collect();
    let candidates: Vec<_> = entries
        .iter()
        .map(|entry| {
            let mut candidate = entry.candidate.clone();
            candidate.workflow_name = id.to_owned();
            candidate
        })
        .collect();
    let candidate = noko_registry::catalog::resolve_workflow(
        &WorkflowQuery {
            name: id.to_owned(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        },
        &candidates,
    )
    .map_err(|_| fail())?;
    let entry = entries
        .iter()
        .find(|entry| entry.candidate.origin_id == candidate.origin_id)
        .ok_or_else(fail)?;
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            name: entry.candidate.workflow_name.clone(),
            scope: WorkflowScope::Auto,
            origin_id: Some(entry.candidate.origin_id.clone()),
            include_deactivated: false,
        })
        .map_err(|_| fail())?;
    if bundle.workflow.id.as_str() != id {
        return Err(fail());
    }
    Ok(bundle)
}

/// Which parents a definition may read, matching the catalog's own rule.
pub(super) struct ParentRule {
    derived: bool,
    siblings: Option<PathBuf>,
}

impl ParentRule {
    pub(super) fn new(entry: &CatalogEntry, bundle: &ResolvedBundle) -> Self {
        let directory = &bundle.configured_workflow_directory;
        let derived = is_derived_directory(directory);
        let siblings = (derived && entry.source == CatalogSource::Direct)
            .then(|| directory.parent().map(PathBuf::from))
            .flatten();
        Self { derived, siblings }
    }

    /// Start a lookup for one load of the definition.
    pub(super) fn parents<'a>(&self, catalog: &'a Catalog) -> Parents<'a> {
        Parents {
            catalog,
            derived: self.derived,
            siblings: self.siblings.clone(),
            pinned: Vec::new(),
        }
    }
}

fn is_derived_directory(directory: &Path) -> bool {
    std::fs::read(directory.join("workflow.json"))
        .is_ok_and(|bytes| noko_workflow::inherit::riela::is_derived(&bytes))
}

pub(super) struct Parents<'a> {
    catalog: &'a Catalog,
    derived: bool,
    siblings: Option<PathBuf>,
    /// Keeps the parents' snapshots readable.
    pub(super) pinned: Vec<Arc<PinnedExecutionRoot>>,
}

impl Parents<'_> {
    /// A derived chain follows Riela's rule. A string-form chain keeps its
    /// catalog-wide lookup until it reaches a derived parent.
    pub(super) fn open(&mut self, id: &WorkflowId) -> Result<BundleSource, BundleError> {
        if self.derived {
            let parent = self
                .catalog
                .open_derived_parent(self.siblings.as_deref(), id)
                .map_err(|error| match error {
                    CatalogError::Bundle(error) => error,
                    other => BundleError::Shared(NodeRefError::Source(other.to_string())),
                })?;
            if !parent.from_sibling {
                self.siblings = None;
            }
            self.pinned.extend(parent.pinned_execution);
            return Ok(parent.source);
        }
        let bundle = catalog_bundle(self.catalog, id.as_str())?;
        self.derived = is_derived_directory(&bundle.configured_workflow_directory);
        BundleSource::direct(&bundle.configured_workflow_directory).map_err(Into::into)
    }
}

impl noko_registry::bundle::noderef::SharedNodeSource for CatalogShared<'_> {
    fn check_activation(&self, id: &str) -> Result<(), NodeRefError> {
        catalog_bundle(self.0, id).map(|_| ())
    }
    fn load_node(&self, id: &str, node_id: &str) -> Result<serde_json::Value, NodeRefError> {
        let bundle = catalog_bundle(self.0, id)?;
        if let Some((_, payload)) = bundle
            .node_payloads
            .iter()
            .find(|(key, _)| key.as_str() == node_id)
        {
            return Ok(payload.clone());
        }
        let node = bundle
            .workflow
            .node_registry
            .iter()
            .chain(&bundle.workflow.nodes)
            .find(|node| node.id.as_str() == node_id)
            .ok_or_else(|| NodeRefError::Source("shared node unavailable".into()))?;
        serde_json::to_value(&node.kind)
            .map_err(|_| NodeRefError::Source("shared node unavailable".into()))
    }
    fn load_materialized_node(
        &self,
        id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, NodeRefError> {
        self.load_node(id, node_id)
    }
}
