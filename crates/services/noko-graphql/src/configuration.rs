//! Isolated configuration GraphQL domain and trusted host provider contract.
use std::sync::Arc;

use crate::Scope;
use async_graphql::{
    Context, ErrorExtensions, InputObject, Json, Object, SimpleObject, async_trait::async_trait,
};
use serde_json::Value;

#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "ConfigurationModelCatalog")]
pub struct ModelCatalog {
    pub vendor: String,
    pub models: Vec<String>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "AssistantConfiguration")]
pub struct AssistantConfiguration {
    pub assistance: String,
    pub vendor: String,
    pub model: String,
    pub model_catalogs: Vec<ModelCatalog>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "AppearanceConfiguration")]
pub struct AppearanceConfiguration {
    pub color_scheme: String,
    pub options: Vec<String>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "HTTPServerConfiguration")]
pub struct HttpConfiguration {
    pub is_enabled: bool,
    pub configured_port: i32,
    pub bound_port: Option<i32>,
    pub restart_required: bool,
    pub state: String,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "WorkflowStorageConfiguration")]
pub struct WorkflowStorageConfiguration {
    pub directory: String,
    pub default_directory: String,
    pub is_default: bool,
    pub cli_workflow_home: String,
}
/// A redacted, host-prepared projection. Never include secrets in these fields.
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "Configuration")]
pub struct ConfigurationView {
    pub profile: String,
    pub revision: i32,
    pub assistant: AssistantConfiguration,
    pub appearance: AppearanceConfiguration,
    pub server: HttpConfiguration,
    pub profiles: Vec<String>,
    pub workflow_directories: Vec<String>,
    pub workflow_storage: Option<WorkflowStorageConfiguration>,
}
#[derive(Clone, Debug, SimpleObject)]
#[graphql(name = "ConfigurationRevision")]
pub struct ConfigurationRevision {
    pub profile: String,
    pub revision: i32,
}

#[derive(Clone, Debug, InputObject)]
#[graphql(name = "UpdateAssistantConfigurationInput")]
pub struct AssistantInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub assistance: Option<String>,
    pub vendor: Option<String>,
    pub model: Option<String>,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "UpdateAppearanceConfigurationInput")]
pub struct AppearanceInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub color_scheme: String,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "UpdateHTTPServerConfigurationInput")]
pub struct HttpInput {
    pub expected_revision: i32,
    pub configured_port: Option<i32>,
    pub is_enabled: Option<bool>,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "ProfileConfigurationInput")]
pub struct ProfileInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub name: String,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "WorkflowDirectoryConfigurationInput")]
pub struct WorkflowDirectoryInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub path: String,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "UpdateWorkflowStorageConfigurationInput")]
pub struct WorkflowStorageInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub directory: Option<String>,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "WorkflowInstanceConfigurationInput")]
pub struct WorkflowInstanceInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub identity: String,
    pub working_directory: Option<String>,
    pub environment_file_path: Option<String>,
    pub environment_variable_updates: Option<Json<Value>>,
    pub environment_variables_to_clear: Option<Vec<String>>,
    pub environment_resolution: Option<Json<Value>>,
    pub clear_environment_resolution: Option<bool>,
    pub workflow_variables: Option<Json<Value>>,
}
#[derive(Clone, Debug, InputObject)]
#[graphql(name = "EventSourceConfigurationInput")]
pub struct EventSourceInput {
    pub expected_revision: i32,
    pub expected_profile: String,
    pub identity: String,
    pub source: Json<Value>,
    pub binding: Json<Value>,
}

/// A single complete host operation, retained even when the host cannot perform it.
#[derive(Clone, Debug)]
pub enum ConfigurationOperation {
    Assistant(AssistantInput),
    Appearance(AppearanceInput),
    Http(HttpInput),
    CreateProfile(ProfileInput),
    RemoveProfile(ProfileInput),
    SwitchProfile(ProfileInput),
    AddWorkflowDirectory(WorkflowDirectoryInput),
    UpdateWorkflowStorage(WorkflowStorageInput),
    UpdateWorkflowInstance(WorkflowInstanceInput),
    RegisterEventSource(EventSourceInput),
}
#[derive(Clone, Debug)]
pub enum ConfigurationResult {
    View(Box<ConfigurationView>),
    Revision(ConfigurationRevision),
}
/// Public rejection codes; provider details are never returned to the caller.
#[derive(Clone, Copy, Debug)]
pub enum ConfigurationError {
    Invalid,
    Conflict,
    Unavailable,
    IoFailure,
}
impl ConfigurationError {
    fn graphql(self) -> async_graphql::Error {
        let (code, message) = match self {
            Self::Invalid => ("INVALID_CONFIGURATION", "invalid configuration"),
            Self::Conflict => (
                "CONFIGURATION_CONFLICT",
                "configuration revision or profile changed",
            ),
            Self::Unavailable => (
                "CONFIGURATION_UNAVAILABLE",
                "configuration action unavailable",
            ),
            Self::IoFailure => ("CONFIGURATION_IO_FAILURE", "configuration operation failed"),
        };
        async_graphql::Error::new(message).extend_with(|_, e| e.set("code", code))
    }
}
/// Trusted host implements durable compare-and-update, validation and redaction.
#[async_trait]
pub trait ConfigurationProvider: Send + Sync + 'static {
    async fn configuration(&self) -> Result<ConfigurationView, ConfigurationError>;
    async fn mutate(
        &self,
        operation: ConfigurationOperation,
    ) -> Result<ConfigurationResult, ConfigurationError>;
}
/// Authority is supplied by the transport host, never by GraphQL arguments.
#[derive(Clone)]
pub struct ConfigurationPrincipal {
    pub authenticated: bool,
    pub scope: Scope,
}
fn gate(ctx: &Context<'_>, required: Scope) -> async_graphql::Result<()> {
    let principal = ctx.data::<ConfigurationPrincipal>().map_err(|_| {
        async_graphql::Error::new("authentication required")
            .extend_with(|_, e| e.set("code", "UNAUTHENTICATED"))
    })?;
    if !principal.authenticated {
        return Err(async_graphql::Error::new("authentication required")
            .extend_with(|_, e| e.set("code", "UNAUTHENTICATED")));
    }
    if !principal.scope.allows(required) {
        return Err(async_graphql::Error::new("scope insufficient")
            .extend_with(|_, e| e.set("code", "FORBIDDEN")));
    }
    Ok(())
}
/// Separately mountable query root.
pub struct ConfigurationQuery(pub Arc<dyn ConfigurationProvider>);
/// Separately mountable mutation root.
pub struct ConfigurationMutation(pub Arc<dyn ConfigurationProvider>);
#[Object]
impl ConfigurationQuery {
    async fn configuration(&self, ctx: &Context<'_>) -> async_graphql::Result<ConfigurationView> {
        gate(ctx, Scope::Read)?;
        self.0
            .configuration()
            .await
            .map_err(ConfigurationError::graphql)
    }
}
impl ConfigurationMutation {
    async fn view(
        &self,
        ctx: &Context<'_>,
        operation: ConfigurationOperation,
    ) -> async_graphql::Result<ConfigurationView> {
        gate(ctx, Scope::Admin)?;
        match self
            .0
            .mutate(operation)
            .await
            .map_err(ConfigurationError::graphql)?
        {
            ConfigurationResult::View(value) => Ok(*value),
            ConfigurationResult::Revision(_) => Err(ConfigurationError::IoFailure.graphql()),
        }
    }
    async fn revision(
        &self,
        ctx: &Context<'_>,
        operation: ConfigurationOperation,
    ) -> async_graphql::Result<ConfigurationRevision> {
        gate(ctx, Scope::Admin)?;
        match self
            .0
            .mutate(operation)
            .await
            .map_err(ConfigurationError::graphql)?
        {
            ConfigurationResult::Revision(value) => Ok(value),
            ConfigurationResult::View(_) => Err(ConfigurationError::IoFailure.graphql()),
        }
    }
}
#[Object]
impl ConfigurationMutation {
    async fn update_assistant_configuration(
        &self,
        ctx: &Context<'_>,
        input: AssistantInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::Assistant(input))
            .await
    }
    async fn update_appearance_configuration(
        &self,
        ctx: &Context<'_>,
        input: AppearanceInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::Appearance(input))
            .await
    }
    #[graphql(name = "updateHTTPServerConfiguration")]
    async fn update_http_server_configuration(
        &self,
        ctx: &Context<'_>,
        input: HttpInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::Http(input)).await
    }
    async fn create_profile_configuration(
        &self,
        ctx: &Context<'_>,
        input: ProfileInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::CreateProfile(input))
            .await
    }
    async fn remove_profile_configuration(
        &self,
        ctx: &Context<'_>,
        input: ProfileInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::RemoveProfile(input))
            .await
    }
    async fn switch_profile_configuration(
        &self,
        ctx: &Context<'_>,
        input: ProfileInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::SwitchProfile(input))
            .await
    }
    async fn add_workflow_directory_configuration(
        &self,
        ctx: &Context<'_>,
        input: WorkflowDirectoryInput,
    ) -> async_graphql::Result<ConfigurationRevision> {
        self.revision(ctx, ConfigurationOperation::AddWorkflowDirectory(input))
            .await
    }
    async fn update_workflow_storage_configuration(
        &self,
        ctx: &Context<'_>,
        input: WorkflowStorageInput,
    ) -> async_graphql::Result<ConfigurationView> {
        self.view(ctx, ConfigurationOperation::UpdateWorkflowStorage(input))
            .await
    }
    async fn update_workflow_instance_configuration(
        &self,
        ctx: &Context<'_>,
        input: WorkflowInstanceInput,
    ) -> async_graphql::Result<ConfigurationRevision> {
        self.revision(ctx, ConfigurationOperation::UpdateWorkflowInstance(input))
            .await
    }
    async fn register_event_source_configuration(
        &self,
        ctx: &Context<'_>,
        input: EventSourceInput,
    ) -> async_graphql::Result<ConfigurationRevision> {
        self.revision(ctx, ConfigurationOperation::RegisterEventSource(input))
            .await
    }
}
