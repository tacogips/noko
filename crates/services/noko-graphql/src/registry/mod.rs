//! Workflow Registry GraphQL types and host provider contract.

mod input;
mod output;
mod provider;

use async_graphql::async_trait::async_trait;

pub use input::{
    ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterMutableWorkflowInput,
    RegisterWorkflow, RegistrySource, SetWorkflowActivationInput, UpdateMutableWorkflowInput,
    UpdateWorkflow, WorkflowActivationState, WorkflowBundleReferenceInput,
    WorkflowBundleReferenceKind, WorkflowDefinition, WorkflowFilter, WorkflowJsonObject,
    WorkflowProvenance, WorkflowRegistryScope, WorkflowRegistrySourceKind, WorkflowRetireMode,
    WorkflowTargetInput,
};
pub use output::{
    WorkflowListPayload, WorkflowMutationPayload, WorkflowQueryPayload, WorkflowRegistryDiagnostic,
    WorkflowRegistryEntry, WorkflowRegistryError, WorkflowRegistryErrorCode,
};
pub use provider::{
    HostResolvedWorkflowBundle, HostWorkflowRegistryProvider, WorkflowBundleResolver,
};

/// Registry identity supplied by the authenticated host, never by GraphQL input.
///
/// Providers use the identity and authoring grant for projection and retain-handle
/// verification. A local bundle still requires the host provider to resolve it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistryPrincipal {
    pub id: String,
    pub locally_trusted: bool,
    pub authoring: bool,
}

/// Workflow registry operations supplied by the host domain adapter.
///
/// Implementations enforce storage authority, optimistic concurrency and
/// principal-bound `$nokoRetain`/`$rielaRetain` resolution. Outputs exposed to
/// the schema must already be appropriate for the given principal.
#[async_trait]
pub trait WorkflowRegistryProvider: Send + Sync + 'static {
    async fn workflows(
        &self,
        principal: &RegistryPrincipal,
        filter: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode>;

    async fn workflow(
        &self,
        principal: &RegistryPrincipal,
        target: WorkflowTargetInput,
    ) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode>;

    async fn register_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        request: RegisterWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode>;

    async fn update_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        request: UpdateWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode>;

    async fn delete_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        input: DeleteMutableWorkflowInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode>;

    async fn set_workflow_activation(
        &self,
        principal: &RegistryPrincipal,
        input: SetWorkflowActivationInput,
        state: WorkflowActivationState,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode>;

    async fn consolidate_workflows(
        &self,
        principal: &RegistryPrincipal,
        input: ConsolidateWorkflowsInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode>;
}
