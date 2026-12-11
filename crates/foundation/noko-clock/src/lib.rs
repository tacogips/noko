//! Injectable wall clock and deterministic test clock.
use std::{future::Future, pin::Pin, time::Duration};

mod fake;
mod monotonic;
mod system;
pub use fake::FakeClock;
pub use monotonic::MonotonicInstant;
pub use system::SystemClock;

/// A UTC wall-clock instant.
pub type InstantUtc = chrono::DateTime<chrono::Utc>;

/// An injectable wall clock and asynchronous sleeper.
pub trait Clock: Send + Sync {
    fn now(&self) -> InstantUtc;
    /// Reads the monotonic clock; use this to measure elapsed time.
    ///
    /// The default reads the real Tokio clock, even for a custom [`Clock`]
    /// whose wall time is simulated. Override it to simulate monotonic time.
    fn monotonic_now(&self) -> MonotonicInstant {
        MonotonicInstant::system_now()
    }
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
}
