//! Narrow access to internal validation for the formal oracle.

/// Validate an input value against a schema type.
#[must_use]
pub fn valid_schema_type(
    value: &serde_json::Value,
    ty: &crate::TypeRef,
    schema: &dyn crate::SchemaView,
    depth: usize,
) -> bool {
    crate::document::valid_schema_type(value, ty, schema, depth)
}
