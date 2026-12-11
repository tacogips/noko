//! Relational differential tests for persistent stores.
//!
//! Store adapter snapshots return `Result<LogicalSnapshot, String>` because
//! SQL reads can fail. Such failures are infrastructure errors, and the
//! session and specialist adapters should use the same fallible signature.
pub mod catalog;
pub mod migration;
pub mod op;
pub mod session;
pub mod snapshot;
pub mod specialist;
pub mod transcript;
pub mod work;

pub use op::{CompareError, ErrorClass, RelOracle, StoreAdapter, compare_ops};
pub use snapshot::{CanonValue, LogicalRow, LogicalSnapshot};
