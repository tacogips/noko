//! Host-owned adapter for the registry's principal-bound web provider.
use super::*;
use async_graphql::async_trait::async_trait;
use noko_redact::Redactor;
use noko_registry::coordinator::consolidate::{DeactivateConsolidation, DeleteConsolidation};
use noko_registry::{
    activation::ActivationRecord,
    catalog::{
        CatalogEntry, CatalogError, CatalogScope, CatalogSource, ResolveError, WorkflowQuery,
        WorkflowScope,
    },
    gqlprovider::{
        GraphqlRegistryProvider, ProviderError, RegistryFilter, RegistryProvenance,
        RegistrySourceKind, WebRegistryProvider,
    },
    mutable::{MutableError, MutableRegistration},
    service::RegistryService,
};
use std::{path::PathBuf, sync::Arc};
use zeroize::Zeroizing;

/// A bundle selected and authorized by the host, not interpreted as a client path.
pub struct HostResolvedWorkflowBundle {
    pub workflow_id: String,
    pub directory: PathBuf,
    /// Revision observed and authorized by the host for a bundle replacement.
    pub expected_revision: Option<String>,
}

/// Host authority for resolving an opaque bundle reference.
pub trait WorkflowBundleResolver: Send + Sync + 'static {
    fn resolve(
        &self,
        principal: &RegistryPrincipal,
        reference: &WorkflowBundleReferenceInput,
    ) -> Result<HostResolvedWorkflowBundle, WorkflowRegistryErrorCode>;
}

/// Registry service and projection credentials supplied by the host.
pub struct HostWorkflowRegistryProvider {
    service: RegistryService,
    retain_key: Zeroizing<Vec<u8>>,
    redactor: Redactor,
    bundle_resolver: Option<Arc<dyn WorkflowBundleResolver>>,
    is_active: Arc<dyn Fn(&str) -> bool + Send + Sync>,
}

impl HostWorkflowRegistryProvider {
    /// Construct with the host's existing service, retain key and redactor.
    pub fn new(
        service: RegistryService,
        retain_key: Vec<u8>,
        redactor: Redactor,
    ) -> Result<Self, WorkflowRegistryErrorCode> {
        if retain_key.is_empty() {
            return Err(WorkflowRegistryErrorCode::WorkflowRegistryUnavailable);
        }
        Ok(Self {
            service,
            retain_key: Zeroizing::new(retain_key),
            redactor,
            bundle_resolver: None,
            is_active: Arc::new(|_| false),
        })
    }

    /// Install an explicit host-controlled bundle authority.
    #[must_use]
    pub fn with_bundle_resolver(mut self, resolver: Arc<dyn WorkflowBundleResolver>) -> Self {
        self.bundle_resolver = Some(resolver);
        self
    }

    /// Set the host's authoritative active-workflow lookup for bundle validation.
    #[must_use]
    pub fn with_active_workflow_lookup(
        mut self,
        lookup: Arc<dyn Fn(&str) -> bool + Send + Sync>,
    ) -> Self {
        self.is_active = lookup;
        self
    }

    fn bundle(
        &self,
        principal: &RegistryPrincipal,
        reference: &WorkflowBundleReferenceInput,
    ) -> Result<HostResolvedWorkflowBundle, WorkflowRegistryErrorCode> {
        if !principal.locally_trusted {
            return Err(WorkflowRegistryErrorCode::UnsupportedBundleReference);
        }
        self.bundle_resolver
            .as_ref()
            .ok_or(WorkflowRegistryErrorCode::UnsupportedBundleReference)?
            .resolve(principal, reference)
    }

    fn web<'a>(
        &'a self,
        principal: &'a RegistryPrincipal,
    ) -> Result<WebRegistryProvider<'a>, WorkflowRegistryErrorCode> {
        WebRegistryProvider::new(
            &self.service,
            &principal.id,
            &self.retain_key,
            &self.redactor,
            principal.authoring,
        )
        .map_err(map_error)
    }
}

fn write_allowed(principal: &RegistryPrincipal) -> Result<(), WorkflowRegistryErrorCode> {
    if principal.authoring {
        Ok(())
    } else {
        Err(WorkflowRegistryErrorCode::Forbidden)
    }
}
fn scope(scope: WorkflowRegistryScope) -> WorkflowScope {
    match scope {
        WorkflowRegistryScope::Auto => WorkflowScope::Auto,
        WorkflowRegistryScope::Project => WorkflowScope::Project,
        WorkflowRegistryScope::User => WorkflowScope::User,
    }
}
fn target(input: WorkflowTargetInput, include_deactivated: bool) -> WorkflowQuery {
    WorkflowQuery {
        scope: scope(input.scope.unwrap_or(WorkflowRegistryScope::Auto)),
        name: input.workflow_id,
        origin_id: input.origin_id,
        include_deactivated,
    }
}
fn active(state: WorkflowActivationState) -> bool {
    state == WorkflowActivationState::Active
}
fn activation(state: WorkflowActivationState) -> Option<ActivationRecord> {
    (!active(state)).then(|| ActivationRecord {
        reason: "deactivated by registry request".into(),
    })
}
fn revision(value: Option<String>) -> Result<String, WorkflowRegistryErrorCode> {
    value
        .filter(|v| !v.trim().is_empty())
        .ok_or(WorkflowRegistryErrorCode::InvalidWorkflow)
}
fn map_error(error: ProviderError) -> WorkflowRegistryErrorCode {
    use WorkflowRegistryErrorCode as E;
    match error {
        ProviderError::Invalid => E::InvalidWorkflow,
        ProviderError::Conflict => E::RegistryConflict,
        ProviderError::Mutable(MutableError::RegistryConflict)
        | ProviderError::Catalog(CatalogError::Mutable(MutableError::RegistryConflict)) => {
            E::RegistryConflict
        }
        ProviderError::Catalog(CatalogError::DuplicateWorkflow) => E::DuplicateWorkflow,
        ProviderError::Catalog(CatalogError::Resolve(ResolveError::NotFound)) => {
            E::WorkflowNotFound
        }
        ProviderError::Catalog(CatalogError::Resolve(ResolveError::InvalidOrigin)) => {
            E::InvalidOrigin
        }
        ProviderError::Catalog(CatalogError::Resolve(ResolveError::WorkflowDeactivated)) => {
            E::WorkflowDeactivated
        }
        ProviderError::Mutable(MutableError::Invalid | MutableError::DerivedUnsupported)
        | ProviderError::Catalog(CatalogError::Mutable(MutableError::DerivedUnsupported))
        | ProviderError::Catalog(CatalogError::InvalidSource)
        | ProviderError::Catalog(CatalogError::Mutable(MutableError::Invalid)) => {
            E::InvalidWorkflow
        }
        _ => E::RegistryIoFailure,
    }
}
fn entry(
    entry: CatalogEntry,
    description: Option<String>,
    definition: Option<WorkflowJsonObject>,
    revision: Option<String>,
) -> WorkflowRegistryEntry {
    WorkflowRegistryEntry {
        origin_id: entry.candidate.origin_id,
        workflow_id: entry.workflow_id,
        name: entry.candidate.workflow_name,
        description,
        scope: match entry.scope {
            CatalogScope::Project => WorkflowRegistryScope::Project,
            CatalogScope::User => WorkflowRegistryScope::User,
        },
        source_kind: if entry.source == CatalogSource::Package {
            WorkflowRegistrySourceKind::Package
        } else {
            WorkflowRegistrySourceKind::Workflow
        },
        provenance: if entry.mutable {
            WorkflowProvenance::Mutable
        } else {
            WorkflowProvenance::Immutable
        },
        mutable: entry.mutable,
        activation_state: if entry.candidate.active {
            WorkflowActivationState::Active
        } else {
            WorkflowActivationState::Deactivated
        },
        valid: entry.candidate.integrity == noko_registry::IntegrityStatus::Verified,
        package_name: None,
        package_version: None,
        definition,
        definition_revision: revision,
        diagnostics: Vec::new(),
    }
}
fn projection(
    web: &WebRegistryProvider<'_>,
    query: &WorkflowQuery,
) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode> {
    let p = web.workflow(query).map_err(map_error)?;
    let description = p
        .definition
        .get("description")
        .and_then(|v| v.as_str())
        .map(str::to_owned);
    let definition =
        WorkflowJsonObject::new(p.definition).ok_or(WorkflowRegistryErrorCode::InvalidWorkflow)?;
    Ok(entry(
        p.entry,
        description,
        Some(definition),
        Some(p.revision),
    ))
}
fn mutation(
    web: &WebRegistryProvider<'_>,
    result: MutableRegistration,
    deleted: bool,
) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
    let workflow = if deleted {
        None
    } else {
        Some(projection(
            web,
            &WorkflowQuery {
                scope: WorkflowScope::User,
                name: result.workflow_id.as_str().into(),
                origin_id: Some(result.origin_id),
                include_deactivated: true,
            },
        )?)
    };
    Ok(WorkflowMutationPayload {
        accepted: true,
        overwritten: false,
        workflow,
        retired_workflows: Vec::new(),
        errors: Vec::new(),
    })
}
#[async_trait]
impl WorkflowRegistryProvider for HostWorkflowRegistryProvider {
    async fn workflows(
        &self,
        principal: &RegistryPrincipal,
        filter: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
        let f = RegistryFilter {
            query: filter.query,
            description: filter.description,
            scope: filter.scope.map(scope),
            source_kind: filter.source_kind.map(|s| match s {
                WorkflowRegistrySourceKind::Workflow => RegistrySourceKind::Workflow,
                WorkflowRegistrySourceKind::Package => RegistrySourceKind::Package,
            }),
            provenance: filter.provenance.map(|p| match p {
                WorkflowProvenance::Mutable => RegistryProvenance::Mutable,
                WorkflowProvenance::Immutable => RegistryProvenance::Immutable,
            }),
            mutable: filter.mutable,
            active: filter.activation_state.map(active),
        };
        self.web(principal)?
            .workflows(&f)
            .map(|items| {
                items
                    .into_iter()
                    .map(|i| entry(i.entry, i.description, None, None))
                    .collect()
            })
            .map_err(|e| {
                if matches!(e, ProviderError::Invalid) {
                    WorkflowRegistryErrorCode::InvalidFilter
                } else {
                    map_error(e)
                }
            })
    }
    async fn workflow(
        &self,
        principal: &RegistryPrincipal,
        input: WorkflowTargetInput,
    ) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode> {
        projection(&self.web(principal)?, &target(input, true))
    }
    async fn register_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        request: RegisterWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        write_allowed(principal)?;
        if request.overwrite == Some(true) {
            return Err(WorkflowRegistryErrorCode::InvalidWorkflow);
        }
        let web = self.web(principal)?;
        let result = match request.source {
            RegistrySource::Definition(definition) => web
                .register(
                    definition.as_bytes(),
                    request.activation_state.and_then(activation),
                    &|id| (self.is_active)(id),
                )
                .map_err(map_error)?,
            RegistrySource::Bundle(reference) => {
                let bundle = self.bundle(principal, &reference)?;
                self.service
                    .register(
                        &bundle.workflow_id,
                        &bundle.directory,
                        request.activation_state.and_then(activation),
                        &|id| (self.is_active)(id),
                    )
                    .map_err(|e| map_error(ProviderError::Mutable(e)))?
            }
        };
        mutation(&web, result, false)
    }
    async fn update_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        request: UpdateWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        write_allowed(principal)?;
        let web = self.web(principal)?;
        let query = match request {
            UpdateWorkflow::Definition {
                target: input,
                definition,
                expected_revision,
            } => {
                let query = target(input, true);
                web.update(&query, &expected_revision, definition.as_bytes(), &|id| {
                    (self.is_active)(id)
                })
                .map_err(map_error)?;
                query
            }
            UpdateWorkflow::Bundle {
                target: input,
                bundle,
            } => {
                let bundle = self.bundle(principal, &bundle)?;
                if bundle.workflow_id != input.workflow_id {
                    return Err(WorkflowRegistryErrorCode::InvalidWorkflow);
                }
                let query = target(input, true);
                if query.scope != WorkflowScope::User
                    || query
                        .origin_id
                        .as_deref()
                        .is_none_or(|id| id.trim().is_empty())
                {
                    return Err(WorkflowRegistryErrorCode::InvalidOrigin);
                }
                let expected = revision(bundle.expected_revision)?;
                self.service
                    .update(&query, &expected, &bundle.directory, &|id| {
                        (self.is_active)(id)
                    })
                    .map_err(|e| map_error(ProviderError::Catalog(e)))?;
                query
            }
        };
        Ok(WorkflowMutationPayload {
            accepted: true,
            overwritten: false,
            workflow: Some(projection(&web, &query)?),
            retired_workflows: Vec::new(),
            errors: Vec::new(),
        })
    }
    async fn delete_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        input: DeleteMutableWorkflowInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        write_allowed(principal)?;
        let web = self.web(principal)?;
        let result = web
            .delete(
                &target(input.target, true),
                &revision(input.expected_definition_revision)?,
            )
            .map_err(map_error)?;
        mutation(&web, result, true)
    }
    async fn set_workflow_activation(
        &self,
        principal: &RegistryPrincipal,
        input: SetWorkflowActivationInput,
        state: WorkflowActivationState,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        write_allowed(principal)?;
        let expected = input
            .expected_activation_state
            .ok_or(WorkflowRegistryErrorCode::InvalidWorkflow)?;
        let web = self.web(principal)?;
        let result = web
            .set_activation(
                &target(input.target, true),
                &revision(input.expected_definition_revision)?,
                active(expected),
                activation(state),
            )
            .map_err(map_error)?;
        mutation(&web, result, false)
    }
    async fn consolidate_workflows(
        &self,
        principal: &RegistryPrincipal,
        input: ConsolidateWorkflowsInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        write_allowed(principal)?;
        let bundle = self.bundle(principal, &input.replacement)?;
        let sources: Vec<_> = input
            .sources
            .into_iter()
            .map(|source| target(source, true))
            .collect();
        if sources.iter().any(|source| {
            source.scope != WorkflowScope::User
                || source
                    .origin_id
                    .as_deref()
                    .is_none_or(|id| id.trim().is_empty())
        }) {
            return Err(WorkflowRegistryErrorCode::InvalidOrigin);
        }
        let web = self.web(principal)?;
        let mut retired = sources
            .iter()
            .map(|source| projection(&web, source))
            .collect::<Result<Vec<_>, _>>()?;
        let replacement_activation = if input.activate_replacement.unwrap_or(true) {
            None
        } else {
            activation(WorkflowActivationState::Deactivated)
        };
        let result = match input.retire_mode {
            WorkflowRetireMode::Deactivate => self.service.consolidate(DeactivateConsolidation {
                sources: &sources,
                replacement_id: &bundle.workflow_id,
                replacement: &bundle.directory,
                replacement_activation,
                source_deactivation: ActivationRecord {
                    reason: "consolidated".into(),
                },
            }),
            WorkflowRetireMode::Delete => self.service.consolidate_delete(DeleteConsolidation {
                sources: &sources,
                replacement_id: &bundle.workflow_id,
                replacement: &bundle.directory,
                replacement_activation,
            }),
        }
        .map_err(|e| map_error(ProviderError::Catalog(e)))?;
        if matches!(input.retire_mode, WorkflowRetireMode::Deactivate) {
            for item in &mut retired {
                item.activation_state = WorkflowActivationState::Deactivated;
            }
        }
        let mut payload = mutation(&web, result, false)?;
        payload.retired_workflows = retired;
        Ok(payload)
    }
}
