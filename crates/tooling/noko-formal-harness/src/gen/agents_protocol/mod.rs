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

pub(crate) const GENERATORS: &[super::Generator] = &[
    acp_state_machine::GENERATOR,
    acp_wire::GENERATOR,
    agent_driver_policy::GENERATOR,
    agent_rpc_admission::GENERATOR,
    codex_isolated_resume::GENERATOR,
    gateway_kit_gql_budget::GENERATOR,
    gateway_kit_tier::GENERATOR,
    mesh_delegation::GENERATOR,
    openrouter_decisions::GENERATOR,
    tailcat_bot_mesh::GENERATOR,
    type_safe_decision::GENERATOR,
];
