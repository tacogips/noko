//! Host authority for the embedded shell-check archetype.
use std::collections::BTreeMap;

use noko_adapter::agent_routes::ToolKindGrant;
use noko_orchestrator::{
    archetypes::{ArchetypeKind, Archetypes},
    caps::{ResolvedLaunchPlan, WorkflowOrigin},
};
use noko_workflow::model::NodeId;

pub(super) fn for_plan(
    plan: &ResolvedLaunchPlan,
    policy: &noko_sandbox::SandboxPolicy,
) -> BTreeMap<NodeId, ToolKindGrant> {
    if plan.origin != WorkflowOrigin::Archetype
        || !plan.static_valid
        || !plan.policy_satisfied
        || plan.caps.is_mutating()
        || !policy.write_paths.is_empty()
        || policy.network != noko_sandbox::NetworkPolicy::Denied
    {
        return BTreeMap::new();
    }
    let Ok(archetypes) = Archetypes::load() else {
        return BTreeMap::new();
    };
    if &plan.definition != archetypes.get(ArchetypeKind::ShellCheck) {
        return BTreeMap::new();
    }
    let Ok(id) = NodeId::new("agent") else {
        return BTreeMap::new();
    };
    if !plan.payloads.contains_key(&id) {
        return BTreeMap::new();
    }
    let Ok(grant) = ToolKindGrant::readonly(["read".into(), "search".into(), "execute".into()])
    else {
        return BTreeMap::new();
    };
    BTreeMap::from([(id, grant)])
}
