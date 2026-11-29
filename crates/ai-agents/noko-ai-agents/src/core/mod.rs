//! Shared types and contracts for agent execution.

mod error;
mod secret;
mod types;
mod vendor;

pub use error::*;
pub use secret::*;
pub use types::*;
pub use vendor::*;

/// Version of the agent protocol exposed to callers.
pub const AGENT_PROTOCOL_VERSION: &str = "1.0";
/// A caller-supplied snapshot of environment variables.
pub type EnvMap = std::collections::BTreeMap<String, String>;
