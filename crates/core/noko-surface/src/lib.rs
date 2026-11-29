//! Static control-surface catalog and parity verification.
#![forbid(unsafe_code)]

mod catalog;
mod catalog_rows;
mod model;
mod parity;

pub use catalog::catalog;
pub use model::{Availability, Binding, Operation, ParityViolation, SurfaceKind};
pub use parity::{check_surface, check_surface_against, invariant_violations};
