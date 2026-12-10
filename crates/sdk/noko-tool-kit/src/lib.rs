//! Shared interfaces and bounded operation execution for plugins.

pub mod builders;
pub mod catalog;
pub mod envelope;
pub mod error;
pub mod graphql;
pub mod runner;
pub mod sdl;
pub mod search;

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub use graphql::validator::formal_hooks;

pub use builders::{BoundVariables, OperationRequest, Selection};
pub use catalog::{
    ArgDef, Catalog, DefinitionKind, FieldDef, NamedType, NamedTypeKind, Operation, OperationKind,
    TypeRef,
};
pub use envelope::{
    Diagnostics, Envelope, EnvelopeError, ExecutionInput, ToolSdk, invoke, parse_cli_output,
};
pub use error::{KitError, ResourceLimitKind};
pub use runner::{EnvMap, ProgressWriter, RunResult, Runner};
