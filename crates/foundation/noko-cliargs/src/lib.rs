//! Shared, environment-independent CLI argument primitives.

#![forbid(unsafe_code)]

pub mod common;
pub mod config_paths;
pub mod error;
pub mod remote;
pub mod scanner;

pub use common::{OutputFormat, Scope};
pub use error::CliArgsError;
pub use remote::{RemoteSelector, validate_remote_selector};
pub use scanner::{Scanner, Token, classify_arg, scan_all};
