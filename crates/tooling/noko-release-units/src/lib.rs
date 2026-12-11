//! Release catalog validation, rendering and vulnerability triage.
#![forbid(unsafe_code)]
pub mod bijection;
pub mod manifest;
pub mod pxdocs;

pub mod render;
pub mod triage;
pub mod validate;

pub use bijection::{CatalogCounts, reconcile_live_catalog};

/// Errors encountered while reading or rendering release data.
#[derive(Debug, thiserror::Error)]
pub enum ReleaseError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid manifest: {0}")]
    Manifest(#[from] toml::de::Error),
    #[error("invalid release data: {0}")]
    Invalid(String),
}
