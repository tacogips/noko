//! Trusted, invocation-scoped resources for fresh workflow apply.
use super::{WorkflowOpsGrant, apply_dispatch::ApplyPort};
use noko_plugin::invocation::ScopeSet;
use noko_registry::{catalog::Catalog, mutable::MutableRegistry, service::RegistryService};
use noko_workflow::{
    model::WorkflowId,
    validate::{PluginCatalog, ResolvedPluginAction, ValidationContext},
};
use std::{collections::BTreeSet, sync::Arc};

/// Policy and registry resources selected by the host, never by workflow input.
pub struct ApplyHostResources {
    pub owner: String,
    pub origin: String,
    pub workflow: WorkflowId,
    pub registry: MutableRegistry,
    pub service: Arc<RegistryService>,
    pub plugins: PluginCatalog,
    pub actions: Vec<ResolvedPluginAction>,
    pub active: Arc<dyn Fn(&str) -> bool + Send + Sync>,
    pub excluded: BTreeSet<String>,
}
impl ApplyHostResources {
    pub(super) fn port(&self) -> ApplyPort<'_> {
        ApplyPort {
            service: &self.service,
            validation: ValidationContext {
                catalog: &self.plugins,
                actions: &self.actions,
            },
            active: &*self.active,
            excluded: &self.excluded,
            #[cfg(test)]
            fence_hook: &|_| {},
        }
    }
}

pub(crate) struct ApplyPortContext<'a> {
    pub resources: Option<&'a Arc<ApplyHostResources>>,
    pub grant: Option<&'a WorkflowOpsGrant>,
    pub ceiling: &'a ScopeSet,
    pub owner: Option<&'a str>,
    pub origin: &'a str,
    pub catalog_origin: Option<&'a String>,
    pub workflow: &'a WorkflowId,
    pub catalog: Option<&'a Arc<Catalog>>,
}
pub(crate) fn provision(context: ApplyPortContext<'_>) -> Option<Arc<ApplyHostResources>> {
    let ApplyPortContext {
        resources,
        grant,
        ceiling,
        owner,
        origin,
        catalog_origin,
        workflow,
        catalog,
    } = context;
    let resources = resources?;
    let grant = grant?;
    let id = "noko/improve-workflow-apply";
    if owner != Some(resources.owner.as_str())
        || grant.owner != resources.owner
        || &resources.workflow != workflow
        || &grant.workflow_id != workflow
        || origin != resources.origin
        || catalog_origin.map(String::as_str) != Some(origin)
        || grant.pinned.as_ref().is_none_or(|p| p.origin_id != origin)
        || !grant.allowed.contains(id)
        || !ceiling.contains(id)
        || catalog.is_none_or(|c| !resources.service.uses_catalog(&resources.registry, c))
    {
        return None;
    }
    Some(resources.clone())
}
