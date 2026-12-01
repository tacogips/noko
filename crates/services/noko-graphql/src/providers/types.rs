//! GraphQL contract types for provider, pairing and remote operations.
use async_graphql::{InputObject, SimpleObject};

#[derive(Clone, SimpleObject)]
pub struct BotOrigin {
    pub remote: String,
    pub server_id: Option<String>,
    pub server_name: Option<String>,
    pub verified: bool,
    pub connection: String,
    pub observed_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct CatalogModel {
    pub id: String,
    pub label: Option<String>,
    pub sources: Vec<String>,
    pub reasoning_efforts: Vec<String>,
    pub service_tiers: Vec<String>,
    pub modes: Vec<String>,
    pub observed_at: Option<String>,
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct ProviderInstance {
    pub instance_id: String,
    pub driver: String,
    pub label: Option<String>,
    pub account: Option<String>,
    pub built_in: bool,
    pub availability: Option<String>,
    pub authentication: Option<String>,
    pub version: Option<String>,
    pub failures: Vec<String>,
    pub probed_at: Option<String>,
    pub models: Vec<CatalogModel>,
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct ModelCatalogPayload {
    pub providers: Vec<ProviderInstance>,
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct ProviderListPayload {
    pub providers: Vec<ProviderInstance>,
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct ProviderPayload {
    pub provider: ProviderInstance,
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct PairingGrant {
    pub grant_id: String,
    pub client_name: String,
    pub scope: String,
    pub created_at: String,
    pub last_used_at: Option<String>,
    pub revoked_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct PairingGrantListPayload {
    pub grants: Vec<PairingGrant>,
}

#[derive(Clone, SimpleObject)]
pub struct PairingCodePayload {
    pub code: String,
    pub expires_at: String,
    pub address: String,
    pub scope: String,
}

#[derive(Clone, SimpleObject)]
pub struct RemoteSummary {
    pub name: String,
    pub address: String,
    pub server_name: String,
    pub scope: String,
    pub last_seen_at: Option<String>,
    pub connection: String,
}

#[derive(Clone, SimpleObject)]
pub struct RemoteListPayload {
    pub active: String,
    pub remotes: Vec<RemoteSummary>,
}

#[derive(Clone, InputObject)]
pub struct SaveProviderInstanceInput {
    pub instance_id: String,
    pub driver: Option<String>,
    pub label: Option<String>,
    pub account: Option<String>,
    pub provider_name: Option<String>,
    pub provider_proxy: Option<String>,
    pub api_key_environment: Option<String>,
    pub custom_models: Option<Vec<String>>,
    #[graphql(skip)]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RefreshProvidersInput {
    pub instance_id: Option<String>,
    #[graphql(skip)]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RemoveProviderInstanceInput {
    pub instance_id: String,
    #[graphql(skip)]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct MintPairingCodeInput {
    pub address: String,
    pub scope: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RevokePairingGrantInput {
    pub grant_id: String,
}

#[derive(Clone, InputObject)]
pub struct AddRemoteInput {
    pub name: String,
    pub code: String,
    pub client_name: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RemoveRemoteInput {
    pub name: String,
}

#[derive(Clone, InputObject)]
pub struct UseRemoteInput {
    pub name: String,
}
