//! Orchestrator extension service.
#![forbid(unsafe_code)]

pub mod approval;
pub mod archetypes;
pub mod caps;
pub mod coalesce;
pub mod control;
pub mod db;
pub mod discovery;
pub mod distill;
pub mod host;
pub mod ids;
pub mod inbox;
pub mod knowledge_bot;
pub mod launcher;
pub mod merge_queue;
pub mod monitor;
pub mod output_ref;
pub mod persona;
pub mod receipt;
pub mod resolver;
pub mod router;
pub mod send;
pub mod state;
pub mod task_host_acceptance;
pub mod task_pool;

pub mod worktree;

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub use resolver::formal_hooks;
