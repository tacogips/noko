//! Profile-scoped GraphQL inventory, admission and executable domain composition.

use noko_workspace_hack as _;

mod authorization;
pub mod configuration;
pub mod console;
pub mod definition;
pub mod execution;
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub use crate::execution::formal_hooks::{loop_admission, recover_loop_iterations};
    pub use crate::preflight::formal_authorize_plugin_document as authorize_plugin_document;
}
pub mod handover;
pub mod instance_views;
mod inventory;
pub mod loop_views;
mod manager;
pub mod operator;
pub mod plugin;
mod preflight;
mod principal;
mod profiles;
pub mod providers;
pub mod registry;
pub mod routine;
mod schema;
pub mod session_views;

pub use authorization::{
    AllRootScopePolicy, RootAuthorizationError, Scope, ScopePolicy, authorize_roots, required_scope,
};
pub use inventory::{Domain, RootField, RootKind, config_mutation_fields, root_field, root_fields};
pub use preflight::{
    GRAPHQL_MAX_BODY_BYTES, GRAPHQL_MAX_DECODED_REPORT_BYTES, GRAPHQL_MAX_REPORT_BODY_BYTES,
    GraphqlError, GraphqlPreflight, validate_decoded_report_size, validate_document,
};
pub use principal::{GraphqlPrincipal, HostPrincipal};
pub use profiles::HostSurfaceProfile;
pub use schema::{GraphqlProviderBundle, GraphqlSchema, ViewSources};

/// Construct manager roots for integration tests without exposing them in production.
#[cfg(feature = "test-support")]
pub fn manager_test_schema(
    provider: std::sync::Arc<dyn execution::ExecutionProvider>,
) -> async_graphql::Schema<
    impl async_graphql::ObjectType,
    impl async_graphql::ObjectType,
    async_graphql::EmptySubscription,
> {
    async_graphql::Schema::build(
        manager::ManagerQuery(provider.clone()),
        manager::ManagerMutation(provider),
        async_graphql::EmptySubscription,
    )
    .finish()
}

/// Execute an operator query with a synthetic transport identity for integration tests.
#[cfg(feature = "test-support")]
pub async fn operator_test_execute(
    host: std::sync::Arc<dyn operator::InstanceControlHost>,
    scope: Scope,
    authenticated: bool,
    owner: &str,
    query: &str,
) -> async_graphql::Response {
    let principal = registry::RegistryPrincipal {
        id: owner.into(),
        locally_trusted: false,
        authoring: false,
    };
    let schema = async_graphql::Schema::build(
        operator::OperatorQuery,
        operator::OperatorMutation,
        async_graphql::EmptySubscription,
    )
    .finish();
    schema
        .execute(
            async_graphql::Request::new(query)
                .data(host)
                .data(operator::OperatorAuthentication(authenticated))
                .data(execution::ExecutionPrincipal::from_registry(
                    &principal, scope,
                )),
        )
        .await
}

mod offload;
