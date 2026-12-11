pub mod bot_drone_lifecycle;
pub mod container_selection;
pub mod media_tool_container;
pub mod plugin_graphql_admission;
pub mod plugin_system;
pub mod public_web_policy;
pub mod task_knowledge_model;
mod w10;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(bot_drone_lifecycle::ENTRIES);
    entries.extend_from_slice(container_selection::ENTRIES);
    entries.extend_from_slice(media_tool_container::ENTRIES);
    entries.extend_from_slice(plugin_graphql_admission::ENTRIES);
    entries.extend_from_slice(plugin_system::ENTRIES);
    entries.extend_from_slice(public_web_policy::ENTRIES);
    entries.extend_from_slice(task_knowledge_model::ENTRIES);
    entries.extend_from_slice(w10::ENTRIES);
    entries
}
