//! Thin access to production validation for the formal harness.

pub use crate::resolvers::MutationError;

pub fn validate_fields(
    fields: &[serde_json::Value],
    value: &serde_json::Value,
) -> Result<(), MutationError> {
    crate::resolvers::validate_fields(fields, value)
}
