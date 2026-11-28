//! Injectable wall clock and deterministic test clock.
use std::{future::Future, pin::Pin, time::Duration};

mod fake;
mod system;
pub use fake::FakeClock;
pub use system::SystemClock;

/// A UTC wall-clock instant.
pub type InstantUtc = chrono::DateTime<chrono::Utc>;

/// An injectable wall clock and asynchronous sleeper.
pub trait Clock: Send + Sync {
    fn now(&self) -> InstantUtc;
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
    fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>;
}
