//! Fixed workflow plugin inventory, keyed by canonical `noko/` identifiers only.

mod data;

pub use data::BUILTIN_WORKFLOW_IDS;

/// The declared package, action and executable tier of an official workflow.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OfficialBinding {
    pub workflow_id: &'static str,
    pub plugin_id: &'static str,
    pub action: &'static str,
    pub executable: &'static str,
    pub declared_host_scopes: &'static [&'static str],
}

/// The 27 retained external action bindings, in plan order. Each canonical
/// workflow identifier appears once.
pub fn retained_external_descriptors() -> impl ExactSizeIterator<Item = OfficialBinding> {
    data::RETAINED.iter().copied()
}

/// Fixed metadata for a canonical official workflow, without opening a plugin.
pub fn official_binding(workflow_id: &str) -> Option<OfficialBinding> {
    retained_external_descriptors()
        .chain(data::ADDITIONAL.iter().copied())
        .find(|binding| binding.workflow_id == workflow_id)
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
