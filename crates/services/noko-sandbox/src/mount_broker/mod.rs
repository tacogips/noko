//! Fail-closed building blocks for the Linux directory broker.
//!
//! These are not an engine adapter: namespace, source provenance, effective
//! guest DAC and lifecycle fencing still need qualification before staging.
mod custody;
mod transport;

pub use custody::{Custody, Grant, Lease, StageFailure};
pub use transport::{DirectorySlot, ReceivedRequest, Rights, receive};
