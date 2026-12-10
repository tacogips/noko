//! Test-only access to the production selection-depth check.

use noko_tool_kit::graphql::ast::Field;

/// Evaluate the same selection depth limit used during preflight.
pub fn selection_depth(fields: &[Field], depth: usize) -> bool {
    crate::preflight::selection_depth(fields, depth)
}
