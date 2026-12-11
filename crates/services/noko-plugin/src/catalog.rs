//! Fixed workflow plugin inventory. Compatibility names are input-only.

mod data;
mod schema;

pub use data::BUILTIN_WORKFLOW_IDS;
pub use schema::{builtin_input_schema, validate_decision_input};

/// User-facing description for a built-in node, when documented in the catalog.
#[must_use]
pub fn builtin_node_description(workflow_id: &str) -> Option<&'static str> {
    (workflow_id == "noko/typesafe-decision").then_some(data::TYPED_DECISION_DESCRIPTION)
}

/// The declared package, action and executable tier of an official workflow.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OfficialBinding {
    pub workflow_id: &'static str,
    pub plugin_id: &'static str,
    pub action: &'static str,
    pub executable: &'static str,
    pub declared_host_scopes: &'static [&'static str],
}

/// The 29 retained upstream descriptor mappings, in plan order. Distinct
/// upstream descriptors can share one canonical action.
pub fn retained_external_descriptors() -> impl ExactSizeIterator<Item = OfficialBinding> {
    data::RETAINED.iter().map(|(_, binding)| *binding)
}

/// Fixed metadata for a canonical official workflow, without opening a plugin.
pub fn official_binding(workflow_id: &str) -> Option<OfficialBinding> {
    retained_external_descriptors()
        .chain(data::ADDITIONAL.iter().copied())
        .find(|binding| binding.workflow_id == workflow_id)
}

pub(super) fn legacy_target(slug: &str) -> Option<&'static str> {
    if matches!(slug, "mail-gateway" | "mail-gateway-read") {
        return Some("gmail-read");
    }
    data::RETAINED
        .iter()
        .find(|(legacy, _)| *legacy == slug)
        .and_then(|(_, binding)| binding.workflow_id.strip_prefix("noko/"))
        .or_else(|| {
            data::ADDITIONAL_ALIASES
                .iter()
                .find_map(|(legacy, canonical)| (*legacy == slug).then_some(*canonical))
        })
}

const fn binding(
    workflow_id: &'static str,
    plugin_id: &'static str,
    action: &'static str,
    executable: &'static str,
) -> OfficialBinding {
    OfficialBinding {
        workflow_id,
        plugin_id,
        action,
        executable,
        declared_host_scopes: &[],
    }
}
