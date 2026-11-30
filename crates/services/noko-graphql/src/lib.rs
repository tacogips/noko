//! Profile-scoped GraphQL inventory, admission and executable domain composition.

use noko_workspace_hack as _;

pub mod ask;
mod authorization;
pub mod bots;
pub mod configuration;
pub mod console;
pub mod definition;
pub mod execution;
pub mod handover;
mod inventory;
pub mod plugin;
mod preflight;
mod profiles;
pub mod providers;
pub mod registry;
pub mod routine;
mod schema;

pub use authorization::{
    AllRootScopePolicy, RootAuthorizationError, Scope, ScopePolicy, authorize_roots, required_scope,
};
pub use inventory::{Domain, RootField, RootKind, config_mutation_fields, root_field, root_fields};
pub use preflight::{
    GRAPHQL_MAX_BODY_BYTES, GRAPHQL_MAX_DECODED_REPORT_BYTES, GRAPHQL_MAX_REPORT_BODY_BYTES,
    GraphqlError, GraphqlPreflight, validate_decoded_report_size, validate_document,
};
pub use profiles::HostSurfaceProfile;
pub use schema::{GraphqlProviderBundle, GraphqlSchema};
