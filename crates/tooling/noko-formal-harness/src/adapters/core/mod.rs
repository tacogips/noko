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

pub fn entries() -> Vec<crate::adapter::AdapterEntry> {
    let mut entries = Vec::new();
    entries.extend_from_slice(cache_bound_io::ENTRIES);
    entries.extend_from_slice(distributed_lease_fence::ENTRIES);
    entries.extend_from_slice(loop_convergence::ENTRIES);
    entries.extend_from_slice(loop_policy::ENTRIES);
    entries.extend_from_slice(memory_search::ENTRIES);
    entries.extend_from_slice(nested_fanout::ENTRIES);
    entries.extend_from_slice(node_stall_watchdog::ENTRIES);
    entries.extend_from_slice(runner_core::ENTRIES);
    entries.extend_from_slice(session_store::ENTRIES);
    entries.extend_from_slice(specialist_store::ENTRIES);
    entries.extend_from_slice(workflow_graph::ENTRIES);
    entries.extend_from_slice(workflow_registry_db::ENTRIES);
    entries.extend_from_slice(workflow_validate::ENTRIES);
    entries
}
