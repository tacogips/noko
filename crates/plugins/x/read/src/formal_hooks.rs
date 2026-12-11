//! Narrow test-only access to X read admission.

use noko_plugin_x_core::error::XErrorCode;
use noko_tool_kit::graphql::ast::Field;

/// Validate lookup page fields using the production selection validator.
pub fn validate_lookup_selection(fields: &[Field]) -> Result<(), XErrorCode> {
    crate::graphql_read::validate_lookup_selection(fields)
}
