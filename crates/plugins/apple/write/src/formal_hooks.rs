//! Narrow access to mutation dispatch for differential verification.
use noko_plugin_apple_core::AppleError;
use serde_json::{Map, Value};
/// Dispatch a mutation through the actual validation path.
pub fn mutate(
    registry: &crate::FullRegistry,
    field: &str,
    args: &Map<String, Value>,
) -> Result<Value, AppleError> {
    registry.mutate(field, args)
}
