use async_graphql::{Enum, SimpleObject};

use super::{
    WorkflowActivationState, WorkflowJsonObject, WorkflowProvenance, WorkflowRegistryScope,
    WorkflowRegistrySourceKind,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Enum)]
pub enum WorkflowRegistryErrorCode {
    WorkflowNotFound,
    WorkflowDeactivated,
    ImmutableWorkflow,
    DuplicateWorkflow,
    InvalidWorkflow,
    InvalidOrigin,
    InvalidFilter,
    InvalidRetireMode,
    UnsupportedBundleReference,
    WorkflowRegistryUnavailable,
    Unauthenticated,
    Forbidden,
    RegistryConflict,
    RegistryIoFailure,
}

#[derive(Debug, Clone, PartialEq, Eq, SimpleObject)]
pub struct WorkflowRegistryError {
    pub code: WorkflowRegistryErrorCode,
    pub message: &'static str,
    pub workflow_id: Option<String>,
    pub origin_id: Option<String>,
}

impl From<WorkflowRegistryErrorCode> for WorkflowRegistryError {
    fn from(code: WorkflowRegistryErrorCode) -> Self {
        use WorkflowRegistryErrorCode::*;
        let message = match code {
            WorkflowNotFound => "workflow was not found",
            WorkflowDeactivated => "workflow is deactivated",
            ImmutableWorkflow => "workflow is immutable",
            DuplicateWorkflow => "workflow already exists",
            InvalidWorkflow => "workflow input is invalid",
            InvalidOrigin => "workflow origin is invalid",
            InvalidFilter => "workflow filter is invalid",
            InvalidRetireMode => "workflow retire mode is invalid",
            UnsupportedBundleReference => "workflow bundle reference is unavailable",
            WorkflowRegistryUnavailable => "workflow registry is unavailable",
            Unauthenticated => "authentication is required",
            Forbidden => "workflow operation is forbidden",
            RegistryConflict => "workflow registry state has changed",
            RegistryIoFailure => "workflow registry operation failed",
        };
        Self {
            code,
            message,
            workflow_id: None,
            origin_id: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, SimpleObject)]
pub struct WorkflowRegistryDiagnostic {
    pub severity: String,
    pub path: Option<String>,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, SimpleObject)]
pub struct WorkflowRegistryEntry {
    pub origin_id: String,
    pub workflow_id: String,
    pub name: String,
    pub description: Option<String>,
    pub scope: WorkflowRegistryScope,
    pub source_kind: WorkflowRegistrySourceKind,
    pub provenance: WorkflowProvenance,
    pub mutable: bool,
    pub activation_state: WorkflowActivationState,
    pub valid: bool,
    pub package_name: Option<String>,
    pub package_version: Option<String>,
    pub definition: Option<WorkflowJsonObject>,
    pub definition_revision: Option<String>,
    pub diagnostics: Vec<WorkflowRegistryDiagnostic>,
}

#[derive(SimpleObject)]
pub struct WorkflowListPayload {
    pub workflows: Vec<WorkflowRegistryEntry>,
    pub errors: Vec<WorkflowRegistryError>,
}

#[derive(SimpleObject)]
pub struct WorkflowQueryPayload {
    pub workflow: Option<WorkflowRegistryEntry>,
    pub errors: Vec<WorkflowRegistryError>,
}

#[derive(SimpleObject)]
pub struct WorkflowMutationPayload {
    pub accepted: bool,
    pub overwritten: bool,
    pub workflow: Option<WorkflowRegistryEntry>,
    pub retired_workflows: Vec<WorkflowRegistryEntry>,
    pub errors: Vec<WorkflowRegistryError>,
}

impl WorkflowMutationPayload {
    pub(crate) fn rejected(error: WorkflowRegistryErrorCode) -> Self {
        Self {
            accepted: false,
            overwritten: false,
            workflow: None,
            retired_workflows: Vec::new(),
            errors: vec![error.into()],
        }
    }
}
