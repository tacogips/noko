//! GraphQL-facing security primitives, independent of the host implementation.
mod policy;
pub mod projection;
mod provider;
pub mod retain;
pub use provider::{
    GraphqlRegistryProvider, ProviderError, RegistryConsolidation, RegistryFilter,
    RegistryListEntry, RegistryProjection, RegistryProvenance, RegistrySourceKind,
    WebRegistryProvider,
};

/// The requested operation under web-principal authorization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebOperation {
    List,
    Read,
    Register,
    Update,
    Delete,
    SetActivation,
    Consolidate,
}

/// Validate restrictions for a web-principal request.
pub fn authorize_web(
    operation: WebOperation,
    user_scope: bool,
    origin_id: Option<&str>,
    inline_definition: Option<&[u8]>,
    expected_revision: Option<&str>,
) -> Result<(), WebAuthorizationError> {
    let exact = matches!(
        operation,
        WebOperation::Read
            | WebOperation::Update
            | WebOperation::Delete
            | WebOperation::SetActivation
    );
    let write = matches!(
        operation,
        WebOperation::Update | WebOperation::Delete | WebOperation::SetActivation
    );
    let inline = matches!(operation, WebOperation::Register | WebOperation::Update);
    if !user_scope
        || operation == WebOperation::Consolidate
        || (exact && origin_id.is_none_or(|origin| origin.trim().is_empty()))
        || (write && expected_revision.is_none_or(|revision| revision.trim().is_empty()))
        || (inline && inline_definition.is_none())
        || inline_definition.is_some_and(|value| value.len() > policy::DEFINITION_LIMIT)
    {
        return Err(WebAuthorizationError);
    }
    Ok(())
}

/// A web request did not meet the provider restrictions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WebAuthorizationError;
