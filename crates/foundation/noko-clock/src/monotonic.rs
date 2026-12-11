//! Monotonic time, unaffected by wall-clock adjustments.
use std::time::Duration;

/// A point on a monotonic timeline.
///
/// Only compare instants obtained from the same [`Clock`](crate::Clock).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct MonotonicInstant(tokio::time::Instant);

impl MonotonicInstant {
    pub(crate) fn new(instant: tokio::time::Instant) -> Self {
        Self(instant)
    }

    /// The current instant of the real (Tokio) monotonic clock.
    pub(crate) fn system_now() -> Self {
        Self(tokio::time::Instant::now())
    }

    /// Time elapsed since `earlier`, or zero if `earlier` is later.
    #[must_use]
    pub fn saturating_duration_since(self, earlier: Self) -> Duration {
        self.0.saturating_duration_since(earlier.0)
    }

    /// This instant moved later by `duration`, if representable.
    #[must_use]
    pub fn checked_add(self, duration: Duration) -> Option<Self> {
        self.0.checked_add(duration).map(Self)
    }
}
