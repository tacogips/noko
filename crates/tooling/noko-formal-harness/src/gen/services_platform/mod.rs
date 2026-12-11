pub mod bot_drone_lifecycle;
pub mod container_selection;
pub mod media_tool_container;
pub mod plugin_graphql_admission;
pub mod plugin_system;
pub mod public_web_policy;
pub mod task_knowledge_model;
mod w10;

pub(crate) const GENERATORS: &[super::Generator] = &[
    bot_drone_lifecycle::GENERATOR,
    container_selection::GENERATOR,
    media_tool_container::GENERATOR,
    plugin_graphql_admission::GENERATOR,
    plugin_system::GENERATOR,
    public_web_policy::GENERATOR,
    task_knowledge_model::GENERATOR,
    w10::POOL,
    w10::TUI,
];
