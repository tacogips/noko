pub mod acp_state_machine;
pub mod acp_wire;
pub mod agent_driver_policy;
pub mod agent_rpc_admission;
pub mod codex_isolated_resume;
pub mod gateway_kit_gql_budget;
pub mod gateway_kit_tier;
pub mod mesh_delegation;
pub mod openrouter_decisions;
pub mod tailcat_bot_mesh;
pub mod type_safe_decision;

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(agent_driver_policy::ENTRIES);
    entries.extend_from_slice(agent_rpc_admission::ENTRIES);
    entries.extend_from_slice(codex_isolated_resume::ENTRIES);
    entries.extend_from_slice(type_safe_decision::ENTRIES);
    entries.extend_from_slice(acp_state_machine::ENTRIES);
    entries.extend_from_slice(acp_wire::ENTRIES);
    entries.extend_from_slice(gateway_kit_gql_budget::ENTRIES);
    entries.extend_from_slice(gateway_kit_tier::ENTRIES);
    entries.extend_from_slice(mesh_delegation::ENTRIES);
    entries.extend_from_slice(openrouter_decisions::ENTRIES);
    entries.extend_from_slice(tailcat_bot_mesh::ENTRIES);
    entries
}
