use noko_registry::{
    bundle::resolved::{BundleSource, ResolvedBundle, load_bundle},
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    definition::document::Document,
};
use noko_workflow::model::WorkflowId;

pub(super) fn document(
    catalog: &Catalog,
    id: &WorkflowId,
    bundle: &ResolvedBundle,
) -> Result<Document, String> {
    if let Some(pin) = &bundle.source_pin {
        return catalog
            .open_pinned_definition(pin)
            .map_err(|e| e.to_string());
    }
    let source = BundleSource::direct(&bundle.configured_workflow_directory)
        .map_err(|e| e.to_string())?
        .with_definition_capture();
    let loaded = load_bundle(
        source,
        Some(id),
        None,
        16 * 1024 * 1024,
        &CatalogShared(catalog),
        |parent| catalog_parent(catalog, parent.as_str()),
    )
    .map_err(|e| e.to_string())?;
    Document::from_bundle(&loaded).map_err(|e| e.to_string())
}

struct CatalogShared<'a>(&'a noko_registry::catalog::Catalog);

fn catalog_bundle(
    catalog: &noko_registry::catalog::Catalog,
    id: &str,
) -> Result<
    noko_registry::bundle::resolved::ResolvedBundle,
    noko_registry::bundle::noderef::NodeRefError,
> {
    let fail = || {
        noko_registry::bundle::noderef::NodeRefError::Source(
            "referenced workflow unavailable".into(),
        )
    };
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

fn catalog_parent(
    catalog: &noko_registry::catalog::Catalog,
    id: &str,
) -> Result<
    noko_registry::bundle::resolved::BundleSource,
    noko_registry::bundle::resolved::BundleError,
> {
    let bundle = catalog_bundle(catalog, id)?;
    noko_registry::bundle::resolved::BundleSource::direct(&bundle.configured_workflow_directory)
        .map_err(Into::into)
}

impl noko_registry::bundle::noderef::SharedNodeSource for CatalogShared<'_> {
    fn check_activation(
        &self,
        id: &str,
    ) -> Result<(), noko_registry::bundle::noderef::NodeRefError> {
        catalog_bundle(self.0, id).map(|_| ())
    }
    fn load_node(
        &self,
        id: &str,
        node_id: &str,
    ) -> Result<serde_json::Value, noko_registry::bundle::noderef::NodeRefError> {
        use noko_registry::bundle::noderef::NodeRefError;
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
    ) -> Result<serde_json::Value, noko_registry::bundle::noderef::NodeRefError> {
        self.load_node(id, node_id)
    }
}
