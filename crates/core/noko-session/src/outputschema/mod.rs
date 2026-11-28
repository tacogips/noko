//! Output schema validation and candidate extraction.
pub mod extract;
pub use extract::extract_candidate;

pub mod regex_engine;

use std::time::Duration;

/// Validation verdict, distinct from a validation error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ValidationStatus {
    Accepted,
    Rejected,
}
/// Per-match execution budgets.
#[derive(Debug, Clone)]
pub struct ValidatorOptions {
    pub pattern_match_timeout: Duration,
    pub backtrack_limit: usize,
}
impl Default for ValidatorOptions {
    fn default() -> Self {
        Self {
            pattern_match_timeout: Duration::from_millis(100),
            backtrack_limit: 100_000,
        }
    }
}
/// Invalid schema or exhausted matching budget.
#[derive(Debug, thiserror::Error)]
pub enum OutputSchemaError {
    #[error("invalid schema: {0}")]
    InvalidSchema(String),
    #[error("pattern match timed out at {path}: {pattern}")]
    PatternMatchTimeout { path: String, pattern: String },
}

pub mod grapheme;
pub mod schema;
pub use schema::validate_output;

mod indic;
