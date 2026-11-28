//! Retry policy and cancellation-aware execution.
mod jitter;
mod loop_exec;
mod policy;

pub use jitter::{Jitter, apply_jitter_ms, cap_delay_ms, sat_add_ms, sat_mul_pow2_ms};
pub use loop_exec::execute;
pub use policy::{RetryError, RetryPolicy, RetryStats, StopReason, Verdict};

/// Maximum representable retry duration in milliseconds.
pub const MAX_DURATION_MS: u64 = 1u64 << 62;
