//! Vendor tool policies and trusted argument templates.
mod presets;
mod template;
pub use crate::core::ToolPolicyPreset;
use crate::core::Vendor;
pub use presets::*;
pub use template::*;
use thiserror::Error;

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum PolicyError {
    #[error("unsupported preset {preset:?} for {vendor}")]
    UnsupportedPreset {
        vendor: Vendor,
        preset: ToolPolicyPreset,
    },
    #[error("template resolution failed: {0}")]
    TemplateResolutionFailed(String),
    #[error("policy blocked: {0}")]
    PolicyBlocked(String),
    #[error("invalid input: {0}")]
    InvalidInput(String),
}
