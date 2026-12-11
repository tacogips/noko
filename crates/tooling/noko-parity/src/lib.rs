//! Types and interfaces for the development-only parity harness.
use noko_workspace_hack as _;

pub mod error;
mod fixture;
pub mod mocks;
pub mod model;
pub mod runner;
pub mod sandbox;
pub mod traits;

pub use error::ParityError;
pub use model::*;
pub use traits::{EvidenceComparator, ProductRunner};
pub mod compare;
pub mod coverage;
pub mod inventory;
pub mod normalize;
pub mod report;
