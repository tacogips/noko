//! Isolated JavaScript boolean filter evaluation.

mod boa;
mod error;

use std::time::Duration;

use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;

pub use boa::BoaFilterEngine;
pub use error::JsError;

/// Limits applied to a single filter evaluation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JsLimits {
    pub max_duration: Duration,
    pub max_instructions: u64,
    pub max_expression_bytes: usize,
    pub max_variable_bytes: usize,
}

impl Default for JsLimits {
    fn default() -> Self {
        Self {
            max_duration: Duration::from_secs(5),
            max_instructions: 1_000_000,
            max_expression_bytes: 64 * 1024,
            max_variable_bytes: 8 * 1024 * 1024,
        }
    }
}

/// Evaluates an expression as a strict JavaScript boolean.
pub trait JsFilterEngine: Send + Sync {
    fn eval_bool(
        &self,
        expr: &str,
        vars: &Map<String, Value>,
        cancel: CancellationToken,
    ) -> Result<bool, JsError>;
}
