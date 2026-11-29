//! Descriptor-pinned filesystem utilities.
mod detached;
mod roots;
mod topology;

pub use detached::Detached;
pub use roots::{PinnedRoot, read_within};
pub use topology::{canonical_directories, validate_topology};
