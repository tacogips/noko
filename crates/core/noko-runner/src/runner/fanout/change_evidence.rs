//! Fanout change evidence: bounded, no-follow capture and reduce.
//!
//! This is cooperative observation at node boundaries, not a write lock.
//! Evidence preserves observed bytes; semantic loss inside one node still
//! needs review.
//!
//! Every branch selects two classes of paths:
//! - source paths keep full content snapshots under the source limits;
//! - artifact roots (tool installs, caches, large binaries) are recorded as
//!   bounded manifests: kind, mode, size, digest and entry counts, never
//!   recursive content.
//!
//! Limit violations and policy rejections surface as structured diagnostics.
//! Reduce failures become evidence instead of discarding sibling results.
//! All state needed by reduce lives in the evidence directory, so a resumed
//! process can reopen it.

mod artifacts;
mod failure;
mod reduce;
mod selection;
mod snapshot;
mod store;
#[cfg(test)]
mod tests;

pub use failure::{FailureCode, FailureContext, SnapshotFailure};
pub use reduce::reduce_failure_description;
pub use selection::{Selection, resolve_selection};
pub use store::EvidenceStore;

pub const SOURCE_PATH_LIMIT: usize = 512;
pub const SOURCE_ENTRY_LIMIT: usize = 512;
pub const SOURCE_FILE_BYTE_LIMIT: u64 = 8_000_000;
pub const SOURCE_TOTAL_BYTE_LIMIT: u64 = 64_000_000;
pub const ARTIFACT_ROOT_LIMIT: usize = 64;
pub const ARTIFACT_ENTRY_SCAN_LIMIT: usize = 200_000;
pub const DEFAULT_OBSERVATION_INLINE_LIMIT: u64 = 200;
pub const MAX_OBSERVATION_INLINE_LIMIT: u64 = 10_000;
