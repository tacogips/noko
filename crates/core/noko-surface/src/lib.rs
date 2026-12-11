//! Static control-surface catalog and parity verification.
#![forbid(unsafe_code)]

mod catalog;
mod catalog_rows;
mod cli_arity;
mod model;
mod parity;

pub use catalog::catalog;
pub use cli_arity::{CliOptionArity, cli_option_arity};
pub use model::{Availability, Binding, Operation, ParityViolation, SurfaceKind};
pub use parity::{check_surface, check_surface_against, invariant_violations};
