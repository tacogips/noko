//! Host-side application primitives.
pub mod canonical_thread;
pub mod editor;
pub mod error;
pub mod paths;
pub mod profiles;
pub mod sandbox_policy;
pub mod supervisor;
pub mod tui_bridge;
pub mod vendor_select;
pub mod voice;

// Dependencies reserved for later app-core integrations.
use noko_flock as _;
use noko_procrun as _;
