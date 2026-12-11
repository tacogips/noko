//! Feature-gated access to collector helpers for differential verification.

use serde_json::{Map, Value};

/// Apply the production seen-state capacity policy.
pub fn bounded_seen(state: &mut Map<String, Value>, maximum: usize) {
    super::bounded_seen(state, maximum);
}

/// Calculate the production index scope.
pub fn index_scope(options: &Value) -> Result<String, super::CollectError> {
    super::index_scope(options)
}
