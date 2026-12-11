//! Narrow access to reader pagination for differential verification.
use noko_plugin_apple_core::AppleError;
use serde_json::{Map, Value};
/// Execute the reader's scoped paginator.
pub fn paginate(
    value: Value,
    args: &Map<String, Value>,
    max_items: u32,
    scope: &str,
) -> Result<Value, AppleError> {
    crate::pagination::paginate(value, args, max_items, scope)
}
