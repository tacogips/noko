pub mod cache_bound_io;
pub mod distributed_lease_fence;
pub mod loop_convergence;
pub mod loop_policy;
pub mod memory_search;
pub mod nested_fanout;
pub mod node_stall_watchdog;
pub mod runner_core;
pub mod session_store;
pub mod specialist_store;
pub mod workflow_graph;
pub mod workflow_registry_db;
pub mod workflow_validate;

pub(crate) const GENERATORS: &[super::Generator] = &[
    cache_bound_io::GENERATOR,
    distributed_lease_fence::GENERATOR,
    loop_convergence::GENERATOR,
    loop_policy::GENERATOR,
    memory_search::GENERATOR,
    nested_fanout::GENERATOR,
    node_stall_watchdog::GENERATOR,
    runner_core::GENERATOR,
    session_store::GENERATOR,
    specialist_store::GENERATOR,
    workflow_graph::GENERATOR,
    workflow_registry_db::GENERATOR,
    workflow_validate::GENERATOR,
];
