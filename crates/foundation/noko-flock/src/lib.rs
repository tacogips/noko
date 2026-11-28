//! Advisory file locks and explicit re-entrant registries.
mod error;
#[cfg(not(unix))]
mod file_other;
#[cfg(unix)]
mod file_unix;
pub mod model;
mod registry;
pub use error::{FlockError, LockMode};
#[cfg(not(unix))]
pub use file_other::LockFile;
#[cfg(unix)]
pub use file_unix::LockFile;
pub use registry::{HeldToken, LockGuard, LockKey, LockRegistry};
