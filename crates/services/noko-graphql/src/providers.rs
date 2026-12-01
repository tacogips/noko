//! Composable provider, pairing and remote GraphQL roots backed by a host adapter.
mod types;
use crate::{RootKind, Scope, required_scope};
use async_graphql::{Context, ErrorExtensions, Object, async_trait::async_trait};
use std::sync::Arc;
pub use types::*;

/// Immutable identity supplied by the authenticated host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BotPrincipal {
    pub id: String,
    pub locally_trusted: bool,
    pub scope: Scope,
}

/// A deliberately opaque failure: backend diagnostics must never enter a response.
#[derive(Debug, Clone, Copy)]
pub struct ProviderError;
impl ProviderError {
    fn graphql(self) -> async_graphql::Error {
        async_graphql::Error::new("provider operation failed")
            .extend_with(|_, e| e.set("code", "PROVIDER_ERROR"))
    }
}
/// Host-provided operations. All output and origin metadata must come from trusted host state.
#[async_trait]
pub trait ProvidersProvider: Send + Sync + 'static {
    async fn model_catalog(
        &self,
        principal: &BotPrincipal,
        provider_instance_id: Option<String>,
        remote: Option<String>,
    ) -> Result<ModelCatalogPayload, ProviderError>;
    async fn providers(
        &self,
        principal: &BotPrincipal,
        remote: Option<String>,
    ) -> Result<ProviderListPayload, ProviderError>;
    async fn provider(
        &self,
        principal: &BotPrincipal,
        instance_id: String,
        remote: Option<String>,
    ) -> Result<ProviderPayload, ProviderError>;
    async fn refresh_providers(
        &self,
        principal: &BotPrincipal,
        input: RefreshProvidersInput,
    ) -> Result<ProviderListPayload, ProviderError>;
    async fn save_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: SaveProviderInstanceInput,
    ) -> Result<ProviderPayload, ProviderError>;
    async fn remove_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: RemoveProviderInstanceInput,
    ) -> Result<ProviderListPayload, ProviderError>;
}
fn principal<'a>(
    ctx: &'a Context<'_>,
    kind: RootKind,
    field: &str,
) -> async_graphql::Result<&'a BotPrincipal> {
    let principal = ctx.data::<BotPrincipal>().map_err(|_| {
        async_graphql::Error::new("unauthenticated")
            .extend_with(|_, e| e.set("code", "UNAUTHENTICATED"))
    })?;
    if !required_scope(kind, field).is_some_and(|required| principal.scope.allows(required)) {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, e| e.set("code", "FORBIDDEN")));
    }
    Ok(principal)
}
/// Query root for host schema composition.
pub struct ProvidersQuery(pub Arc<dyn ProvidersProvider>);
/// Mutation root for host schema composition.
pub struct ProvidersMutation(pub Arc<dyn ProvidersProvider>);
#[Object]
impl ProvidersQuery {
    async fn model_catalog(
        &self,
        ctx: &Context<'_>,
        provider_instance_id: Option<String>,
    ) -> async_graphql::Result<ModelCatalogPayload> {
        self.0
            .model_catalog(
                principal(ctx, RootKind::Query, "modelCatalog")?,
                provider_instance_id,
                None,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn providers(&self, ctx: &Context<'_>) -> async_graphql::Result<ProviderListPayload> {
        self.0
            .providers(principal(ctx, RootKind::Query, "providers")?, None)
            .await
            .map_err(ProviderError::graphql)
    }
    async fn provider(
        &self,
        ctx: &Context<'_>,
        instance_id: String,
    ) -> async_graphql::Result<ProviderPayload> {
        self.0
            .provider(
                principal(ctx, RootKind::Query, "provider")?,
                instance_id,
                None,
            )
            .await
            .map_err(ProviderError::graphql)
    }
}
#[Object]
impl ProvidersMutation {
    async fn refresh_providers(
        &self,
        ctx: &Context<'_>,
        input: RefreshProvidersInput,
    ) -> async_graphql::Result<ProviderListPayload> {
        self.0
            .refresh_providers(
                principal(ctx, RootKind::Mutation, "refreshProviders")?,
                input,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn save_provider_instance(
        &self,
        ctx: &Context<'_>,
        input: SaveProviderInstanceInput,
    ) -> async_graphql::Result<ProviderPayload> {
        self.0
            .save_provider_instance(
                principal(ctx, RootKind::Mutation, "saveProviderInstance")?,
                input,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn remove_provider_instance(
        &self,
        ctx: &Context<'_>,
        input: RemoveProviderInstanceInput,
    ) -> async_graphql::Result<ProviderListPayload> {
        self.0
            .remove_provider_instance(
                principal(ctx, RootKind::Mutation, "removeProviderInstance")?,
                input,
            )
            .await
            .map_err(ProviderError::graphql)
    }
}
