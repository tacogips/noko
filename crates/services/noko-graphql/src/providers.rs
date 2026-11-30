//! Composable provider, pairing and remote GraphQL roots backed by a host adapter.
mod types;
use crate::{RootKind, bots::BotPrincipal, required_scope};
use async_graphql::{Context, ErrorExtensions, Object, async_trait::async_trait};
use std::sync::Arc;
pub use types::*;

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
    async fn pairing_grants(
        &self,
        principal: &BotPrincipal,
    ) -> Result<PairingGrantListPayload, ProviderError>;
    async fn remotes(&self, principal: &BotPrincipal) -> Result<RemoteListPayload, ProviderError>;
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
    async fn mint_pairing_code(
        &self,
        principal: &BotPrincipal,
        input: MintPairingCodeInput,
    ) -> Result<PairingCodePayload, ProviderError>;
    async fn revoke_pairing_grant(
        &self,
        principal: &BotPrincipal,
        input: RevokePairingGrantInput,
    ) -> Result<PairingGrantListPayload, ProviderError>;
    async fn add_remote(
        &self,
        principal: &BotPrincipal,
        input: AddRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError>;
    async fn remove_remote(
        &self,
        principal: &BotPrincipal,
        input: RemoveRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError>;
    async fn use_remote(
        &self,
        principal: &BotPrincipal,
        input: UseRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError>;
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
        remote: Option<String>,
    ) -> async_graphql::Result<ModelCatalogPayload> {
        self.0
            .model_catalog(
                principal(ctx, RootKind::Query, "modelCatalog")?,
                provider_instance_id,
                remote,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn providers(
        &self,
        ctx: &Context<'_>,
        remote: Option<String>,
    ) -> async_graphql::Result<ProviderListPayload> {
        self.0
            .providers(principal(ctx, RootKind::Query, "providers")?, remote)
            .await
            .map_err(ProviderError::graphql)
    }
    async fn provider(
        &self,
        ctx: &Context<'_>,
        instance_id: String,
        remote: Option<String>,
    ) -> async_graphql::Result<ProviderPayload> {
        self.0
            .provider(
                principal(ctx, RootKind::Query, "provider")?,
                instance_id,
                remote,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn pairing_grants(
        &self,
        ctx: &Context<'_>,
    ) -> async_graphql::Result<PairingGrantListPayload> {
        self.0
            .pairing_grants(principal(ctx, RootKind::Query, "pairingGrants")?)
            .await
            .map_err(ProviderError::graphql)
    }
    async fn remotes(&self, ctx: &Context<'_>) -> async_graphql::Result<RemoteListPayload> {
        self.0
            .remotes(principal(ctx, RootKind::Query, "remotes")?)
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
    async fn mint_pairing_code(
        &self,
        ctx: &Context<'_>,
        input: MintPairingCodeInput,
    ) -> async_graphql::Result<PairingCodePayload> {
        self.0
            .mint_pairing_code(
                principal(ctx, RootKind::Mutation, "mintPairingCode")?,
                input,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn revoke_pairing_grant(
        &self,
        ctx: &Context<'_>,
        input: RevokePairingGrantInput,
    ) -> async_graphql::Result<PairingGrantListPayload> {
        self.0
            .revoke_pairing_grant(
                principal(ctx, RootKind::Mutation, "revokePairingGrant")?,
                input,
            )
            .await
            .map_err(ProviderError::graphql)
    }
    async fn add_remote(
        &self,
        ctx: &Context<'_>,
        input: AddRemoteInput,
    ) -> async_graphql::Result<RemoteListPayload> {
        self.0
            .add_remote(principal(ctx, RootKind::Mutation, "addRemote")?, input)
            .await
            .map_err(ProviderError::graphql)
    }
    async fn remove_remote(
        &self,
        ctx: &Context<'_>,
        input: RemoveRemoteInput,
    ) -> async_graphql::Result<RemoteListPayload> {
        self.0
            .remove_remote(principal(ctx, RootKind::Mutation, "removeRemote")?, input)
            .await
            .map_err(ProviderError::graphql)
    }
    async fn use_remote(
        &self,
        ctx: &Context<'_>,
        input: UseRemoteInput,
    ) -> async_graphql::Result<RemoteListPayload> {
        self.0
            .use_remote(principal(ctx, RootKind::Mutation, "useRemote")?, input)
            .await
            .map_err(ProviderError::graphql)
    }
}
