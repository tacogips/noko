//! Host-independent web and Ask providers backed by the registry service.
use super::{
    WebOperation, authorize_web,
    policy::{DEFINITION_LIMIT, definition_fits, display_text},
    projection,
    retain::RetainContext,
};
use crate::{
    activation::ActivationRecord,
    catalog::{CatalogEntry, CatalogError, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{DeactivateConsolidation, DeleteConsolidation},
    mutable::{MutableError, MutableRegistration},
    service::RegistryService,
};
use noko_redact::Redactor;
use ring::digest;
use serde_json::Value;

/// Failure to authorize or execute a web registry request.
#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    #[error("unauthorized or invalid web request")]
    Invalid,
    #[error("registry conflict")]
    Conflict,
    #[error("registry operation failed")]
    Backend,
    #[error(transparent)]
    Catalog(#[from] CatalogError),
    #[error(transparent)]
    Mutable(#[from] MutableError),
}

impl ProviderError {
    fn registry(error: CatalogError) -> Self {
        match error {
            CatalogError::Mutable(MutableError::RegistryConflict)
            | CatalogError::DuplicateWorkflow => Self::Conflict,
            CatalogError::Mutable(MutableError::Invalid)
            | CatalogError::InvalidSource
            | CatalogError::Json(_) => Self::Invalid,
            CatalogError::Resolve(_) => Self::Catalog(error),
            _ => Self::Backend,
        }
    }
}

/// Registry source category exposed to the transport.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegistrySourceKind {
    Workflow,
    Package,
}

/// Whether a workflow is mutable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegistryProvenance {
    Mutable,
    Immutable,
}

/// Optional metadata filters for the registry listing.
#[derive(Debug, Default, Clone)]
pub struct RegistryFilter {
    pub query: Option<String>,
    pub description: Option<String>,
    pub scope: Option<WorkflowScope>,
    pub source_kind: Option<RegistrySourceKind>,
    pub provenance: Option<RegistryProvenance>,
    pub mutable: Option<bool>,
    pub active: Option<bool>,
}

/// A metadata-only registry entry.
#[derive(Debug)]
pub struct RegistryListEntry {
    pub entry: CatalogEntry,
    pub description: Option<String>,
}

/// A mutable entry with an authenticated projected definition and raw revision.
#[derive(Debug)]
pub struct RegistryProjection {
    pub entry: CatalogEntry,
    pub revision: String,
    pub definition: Value,
}

/// The host's explicit source-retirement mode.
pub enum RegistryConsolidation<'a> {
    Deactivate(DeactivateConsolidation<'a>),
    Delete(DeleteConsolidation<'a>),
}

/// Consumer-side registry seam, independent of GraphQL and Ask crates.
pub trait GraphqlRegistryProvider {
    fn workflows(&self, filter: &RegistryFilter) -> Result<Vec<RegistryListEntry>, ProviderError>;

    fn workflow(&self, query: &WorkflowQuery) -> Result<RegistryProjection, ProviderError>;

    fn register(
        &self,
        inline_definition: &[u8],
        activation: Option<ActivationRecord>,
        active: &dyn Fn(&str) -> bool,
    ) -> Result<MutableRegistration, ProviderError>;

    fn update(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        inline_definition: &[u8],
        active: &dyn Fn(&str) -> bool,
    ) -> Result<String, ProviderError>;

    fn delete(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
    ) -> Result<MutableRegistration, ProviderError>;

    fn set_activation(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        expected_active: bool,
        activation: Option<ActivationRecord>,
    ) -> Result<MutableRegistration, ProviderError>;

    fn consolidate(&self) -> Result<(), ProviderError>;

    fn consolidate_workflows(
        &self,
        request: RegistryConsolidation<'_>,
    ) -> Result<MutableRegistration, ProviderError>;
}

/// Web provider with an explicit principal and retain authentication key.
pub struct WebRegistryProvider<'a> {
    service: &'a RegistryService,
    principal: &'a str,
    key: &'a [u8],
    redactor: &'a Redactor,
    authoring: bool,
}

impl<'a> WebRegistryProvider<'a> {
    pub fn new(
        service: &'a RegistryService,
        principal: &'a str,
        key: &'a [u8],
        redactor: &'a Redactor,
        authoring: bool,
    ) -> Result<Self, ProviderError> {
        if principal.is_empty() || principal.contains('\0') || key.is_empty() {
            return Err(ProviderError::Invalid);
        }
        Ok(Self {
            service,
            principal,
            key,
            redactor,
            authoring,
        })
    }

    /// Ask uses a stable principal and authoring projection.
    pub fn ask(
        service: &'a RegistryService,
        key: &'a [u8],
        redactor: &'a Redactor,
    ) -> Result<Self, ProviderError> {
        Self::new(service, "ask", key, redactor, true)
    }

    fn context<'s>(&'s self, origin: &'s str, revision: &'s str) -> RetainContext<'s> {
        RetainContext {
            principal_id: self.principal,
            origin_id: origin,
            revision,
        }
    }

    fn project(&self, value: &Value, origin: &str, revision: &str) -> Result<Value, ProviderError> {
        projection::project(
            self.key,
            &self.context(origin, revision),
            value,
            self.authoring,
            self.redactor,
        )
        .map_err(|_| ProviderError::Invalid)
    }
}

fn revision(bytes: &[u8]) -> String {
    digest::digest(&digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn decode_definition(bytes: &[u8]) -> Result<Value, ProviderError> {
    if bytes.len() > DEFINITION_LIMIT {
        return Err(ProviderError::Invalid);
    }
    let value = serde_json::from_slice(bytes).map_err(|_| ProviderError::Invalid)?;
    if !definition_fits(&value) {
        return Err(ProviderError::Invalid);
    }
    Ok(value)
}

fn authorize_target(
    operation: WebOperation,
    query: &WorkflowQuery,
    inline: Option<&[u8]>,
    expected_revision: Option<&str>,
) -> Result<(), ProviderError> {
    authorize_web(
        operation,
        query.scope == WorkflowScope::User,
        query.origin_id.as_deref(),
        inline,
        expected_revision,
    )
    .map_err(|_| ProviderError::Invalid)
}

impl GraphqlRegistryProvider for WebRegistryProvider<'_> {
    fn workflows(&self, filter: &RegistryFilter) -> Result<Vec<RegistryListEntry>, ProviderError> {
        if filter
            .scope
            .is_some_and(|scope| scope != WorkflowScope::User)
            || filter.source_kind == Some(RegistrySourceKind::Package)
            || filter.provenance == Some(RegistryProvenance::Immutable)
            || filter.mutable == Some(false)
        {
            return Err(ProviderError::Invalid);
        }
        let query = filter.query.as_deref().unwrap_or("").to_lowercase();
        let sought_description = filter.description.as_deref().unwrap_or("").to_lowercase();
        let entries = self
            .service
            .list_user_mutable()
            .map_err(ProviderError::registry)?;
        Ok(entries
            .into_iter()
            .filter_map(|(entry, description)| {
                if filter
                    .active
                    .is_some_and(|active| active != entry.candidate.active)
                {
                    return None;
                }
                let description =
                    description.and_then(|text| display_text(&text, self.redactor, false));
                let searchable = description.as_deref().unwrap_or("").to_lowercase();
                let name = entry.candidate.workflow_name.to_lowercase();
                let id = entry.workflow_id.to_lowercase();
                ((name.contains(&query) || id.contains(&query) || searchable.contains(&query))
                    && searchable.contains(&sought_description))
                .then_some(RegistryListEntry { entry, description })
            })
            .collect())
    }

    fn workflow(&self, query: &WorkflowQuery) -> Result<RegistryProjection, ProviderError> {
        authorize_target(WebOperation::Read, query, None, None)?;
        let (entry, bytes) = self
            .service
            .fetch_user_mutable(query)
            .map_err(ProviderError::registry)?;
        let rev = revision(&bytes);
        let value = decode_definition(&bytes)?;
        let definition = self.project(&value, &entry.candidate.origin_id, &rev)?;
        Ok(RegistryProjection {
            entry,
            revision: rev,
            definition,
        })
    }

    fn register(
        &self,
        inline_definition: &[u8],
        activation: Option<ActivationRecord>,
        active: &dyn Fn(&str) -> bool,
    ) -> Result<MutableRegistration, ProviderError> {
        authorize_web(
            WebOperation::Register,
            true,
            None,
            Some(inline_definition),
            None,
        )
        .map_err(|_| ProviderError::Invalid)?;
        let definition = decode_definition(inline_definition)?;
        if projection::has_handles(&definition) {
            return Err(ProviderError::Invalid);
        }
        self.project(
            &definition,
            "registration-preflight",
            &revision(inline_definition),
        )?;
        self.service
            .register_inline(inline_definition, activation, &|id| active(id))
            .map_err(ProviderError::registry)
    }

    fn update(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        inline_definition: &[u8],
        active: &dyn Fn(&str) -> bool,
    ) -> Result<String, ProviderError> {
        authorize_target(
            WebOperation::Update,
            query,
            Some(inline_definition),
            Some(expected_revision),
        )?;
        let origin = query.origin_id.as_deref().ok_or(ProviderError::Invalid)?;
        let submitted = decode_definition(inline_definition)?;
        let context = self.context(origin, expected_revision);
        self.service
            .update_definition_for_origin(query, expected_revision, &|id| active(id), &|bytes| {
                let current = decode_definition(bytes).map_err(|_| MutableError::Invalid)?;
                let mut expanded = projection::expand(self.key, &context, &current, &submitted)
                    .map_err(|_| MutableError::Invalid)?;
                let replacement = canonical_bytes(&mut expanded)?;
                if replacement.len() > DEFINITION_LIMIT {
                    return Err(MutableError::Invalid);
                }
                self.project(&expanded, origin, &revision(&replacement))
                    .map_err(|_| MutableError::Invalid)?;
                Ok(replacement)
            })
            .map_err(ProviderError::registry)
    }

    fn delete(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
    ) -> Result<MutableRegistration, ProviderError> {
        authorize_target(WebOperation::Delete, query, None, Some(expected_revision))?;
        self.service
            .delete_for_origin(query, expected_revision)
            .map_err(ProviderError::registry)
    }

    fn set_activation(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        expected_active: bool,
        activation: Option<ActivationRecord>,
    ) -> Result<MutableRegistration, ProviderError> {
        authorize_target(
            WebOperation::SetActivation,
            query,
            None,
            Some(expected_revision),
        )?;
        self.service
            .set_activation_for_origin(query, expected_revision, expected_active, activation)
            .map_err(ProviderError::registry)
    }

    fn consolidate(&self) -> Result<(), ProviderError> {
        Err(ProviderError::Invalid)
    }

    fn consolidate_workflows(
        &self,
        _request: RegistryConsolidation<'_>,
    ) -> Result<MutableRegistration, ProviderError> {
        Err(ProviderError::Invalid)
    }
}

fn canonical_bytes(value: &mut Value) -> Result<Vec<u8>, serde_json::Error> {
    value.sort_all_objects();
    serde_json::to_vec(value)
}

#[cfg(test)]
mod canonical_provider_tests {
    #[test]
    fn sorts_nested_definition_objects() {
        let mut value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::canonical_bytes(&mut value).unwrap(),
            br#"{"a":0,"z":{"a":2,"z":1}}"#
        );
    }
}
