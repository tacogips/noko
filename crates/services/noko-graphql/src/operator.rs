//! Authenticated host operations for instances and their environments.
use crate::{Scope, execution::ExecutionPrincipal};
use async_graphql::{Context, ErrorExtensions, Json, Object, async_trait::async_trait};
use serde_json::Value;
use std::sync::Arc;

/// Host-owned implementation of the operator control boundary.
#[async_trait]
pub trait InstanceControlHost: Send + Sync {
    /// Dispatch an operation for the authenticated principal.
    async fn control(&self, owner: &str, operation: &str, input: Value) -> Result<Value, String>;
}

pub(crate) struct OperatorAuthentication(pub bool);
pub(crate) struct OperatorQuery;
pub(crate) struct OperatorMutation;

async fn dispatch(
    ctx: &Context<'_>,
    operation: &str,
    input: Json<Value>,
) -> async_graphql::Result<Json<Value>> {
    let principal = ctx.data::<ExecutionPrincipal>()?;
    if !ctx.data::<OperatorAuthentication>()?.0
        || !principal.scope().allows(Scope::Operate)
        || principal.id().trim().is_empty()
    {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "scope_insufficient")));
    }
    let host = ctx.data::<Arc<dyn InstanceControlHost>>()?;
    host.control(principal.id(), operation, input.0)
        .await
        .map(Json)
        .map_err(async_graphql::Error::new)
}

#[Object]
impl OperatorQuery {
    async fn instance_executions(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "instance.executions", input).await
    }
    async fn environment_status(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "environment.status", input).await
    }
}
#[Object]
impl OperatorMutation {
    async fn instance_reload(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "instance.reload", input).await
    }
    async fn instance_run(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "instance.run", input).await
    }
    async fn instance_cancel(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "instance.cancel", input).await
    }
    async fn environment_reload(
        &self,
        ctx: &Context<'_>,
        input: Json<Value>,
    ) -> async_graphql::Result<Json<Value>> {
        dispatch(ctx, "environment.reload", input).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::registry::RegistryPrincipal;
    use async_graphql::{EmptyMutation, EmptySubscription, Request, Schema};

    struct Host;
    #[async_trait]
    impl InstanceControlHost for Host {
        async fn control(
            &self,
            owner: &str,
            operation: &str,
            input: Value,
        ) -> Result<Value, String> {
            Ok(serde_json::json!({"owner": owner, "operation": operation, "input": input}))
        }
    }

    #[tokio::test]
    async fn operator_authorizes_scope_and_passes_authenticated_owner() {
        let schema = Schema::build(OperatorQuery, EmptyMutation, EmptySubscription).finish();
        let host: Arc<dyn InstanceControlHost> = Arc::new(Host);
        for (scope, authenticated, expected) in [
            (Scope::Read, true, false),
            (Scope::Operate, false, false),
            (Scope::Operate, true, true),
            (Scope::Admin, true, true),
        ] {
            let principal = ExecutionPrincipal::from_registry(
                &RegistryPrincipal {
                    id: "owner".into(),
                    locally_trusted: false,
                    authoring: false,
                },
                scope,
            );
            let request = Request::new(r#"{ environmentStatus(input: {identity: "demo"}) }"#)
                .data(Arc::clone(&host))
                .data(OperatorAuthentication(authenticated))
                .data(principal);
            let result = schema.execute(request).await;
            assert_eq!(result.errors.is_empty(), expected, "{:?}", result.errors);
            if expected {
                assert_eq!(
                    result.data.into_json().unwrap()["environmentStatus"]["owner"],
                    "owner"
                );
            }
        }
    }
}
