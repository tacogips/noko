//! Phase 4A workflow crate.

/// Identity used for trusted local host execution.
pub const LOCAL_OWNER: &str = "local:owner";

pub mod agent_node;
pub mod container_defaults;
pub mod cron;
pub mod decode;
pub mod dynamic;
pub mod expr;
pub mod fanout;
pub mod guest_bundle;
pub mod handover;
pub mod inherit;
pub mod inputfilter;
pub mod instance;
mod json_decode;
pub mod loop_evidence;
pub mod loop_model;
pub mod model;
pub mod overlap;
pub mod placement;
pub mod plugin;
pub mod requirements;
pub mod resolve;
pub mod retry;
pub mod review_finding;
pub mod step_policy;
pub mod validate;
mod yaml_decode;
