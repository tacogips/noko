#![forbid(unsafe_code)]
//! Synchronous GraphQL operations for Apple services.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod document;
mod execute;
mod validate;

pub use document::{GqlLimits, MAX_DOCUMENT_BYTES, MAX_NESTING, coerce_variables, parse_document};
pub use execute::{GqlResponse, ResolverRegistry, execute};
pub use noko_tool_kit::catalog::{OperationKind, TypeRef};
pub use noko_tool_kit::graphql::ast::{Document, Field, GqlValue, VariableDefinition};
pub use validate::{FieldShape, NamedInputType, SchemaView, ValidatedOperation, validate};

/// Print a toolkit catalog using its canonical SDL formatter.
#[must_use]
pub fn print_sdl(catalog: &noko_tool_kit::catalog::Catalog) -> String {
    catalog.sdl()
}
