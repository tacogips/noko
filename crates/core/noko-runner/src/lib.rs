//! Phase 4B runner crate.
#![forbid(unsafe_code)]

pub mod activity;
pub mod attempt;
pub mod dispatch;
pub mod library_events;
pub mod loop_guard;
pub mod memory;
pub mod preflight;
pub mod prompt_guard;
pub mod runner;
pub mod scenario;
pub mod stall;
pub mod supervisor;
pub mod usage;

/// Internal decision functions exposed for formal conformance testing.
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    /// Return the existing effective fanout budget for a child snapshot.
    pub fn effective_maximum(base: u64, child: &noko_session::SessionSnapshot) -> u64 {
        crate::runner::execution::effective_maximum(base, child)
    }
}
