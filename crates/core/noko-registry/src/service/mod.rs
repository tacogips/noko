//! Revision guarded mutable workflow editing.
mod editor_settings;
#[cfg(test)]
mod pin_receipt_tests;
pub use editor_settings::EditorNodeSettings;

use crate::{
    activation::ActivationRecord,
    catalog::{Catalog, CatalogEntry, CatalogError, WorkflowQuery},
    mutable::{MutableError, MutableRegistration, MutableRegistry, store::CatalogSession},
};
use std::path::Path;

/// Public mutation facade backed by the journaled mutable registry.
pub struct RegistryService {
    registry: MutableRegistry,
    catalog: Option<std::sync::Arc<crate::catalog::Catalog>>,
    catalog_bound: bool,
}
impl RegistryService {
    pub fn new(registry: MutableRegistry) -> Self {
        Self {
            registry,
            catalog: None,
            catalog_bound: true,
        }
    }

    /// Configure the normal catalog lookup alongside the mutable mutation backend.
    pub fn with_catalog(registry: MutableRegistry, mut catalog: crate::catalog::Catalog) -> Self {
        let catalog_bound = catalog.bind_registry(&registry);
        Self {
            registry,
            catalog: Some(std::sync::Arc::new(catalog)),
            catalog_bound,
        }
    }

    /// Bind a shared catalog only when it uses the same mutable registry.
    pub fn with_shared_catalog(
        registry: MutableRegistry,
        catalog: std::sync::Arc<Catalog>,
    ) -> Self {
        let catalog_bound = catalog.matches_registry(&registry);
        Self {
            registry,
            catalog: Some(catalog),
            catalog_bound,
        }
    }

    /// Check that mutations and execution use the identical catalog and registry.
    pub fn uses_catalog(
        &self,
        registry: &MutableRegistry,
        catalog: &std::sync::Arc<Catalog>,
    ) -> bool {
        self.catalog_bound
            && self.registry.same_configuration(registry)
            && self
                .catalog
                .as_ref()
                .is_some_and(|current| std::sync::Arc::ptr_eq(current, catalog))
    }

    /// Resolve a configured workflow through the catalog.
    pub fn resolve(
        &self,
        query: &crate::catalog::WorkflowQuery,
    ) -> Result<crate::catalog::CatalogEntry, crate::catalog::CatalogError> {
        if !self.catalog_bound {
            return Err(crate::catalog::CatalogError::InvalidSource);
        }
        self.catalog
            .as_ref()
            .ok_or(crate::catalog::CatalogError::InvalidSource)?
            .resolve(query)
    }

    /// Fetch the raw definition of a configured workflow.
    pub fn fetch(
        &self,
        query: &crate::catalog::WorkflowQuery,
    ) -> Result<(crate::catalog::CatalogEntry, Vec<u8>), crate::catalog::CatalogError> {
        if !self.catalog_bound {
            return Err(crate::catalog::CatalogError::InvalidSource);
        }
        self.catalog
            .as_ref()
            .ok_or(crate::catalog::CatalogError::InvalidSource)?
            .fetch(query)
    }

    /// Publish a replacement and deactivate its configured source origins.
    pub fn consolidate(
        &self,
        request: crate::coordinator::consolidate::DeactivateConsolidation<'_>,
    ) -> Result<MutableRegistration, crate::catalog::CatalogError> {
        self.consolidate_with_hook(request, |_| Ok(()))
    }

    /// Consolidate with a callback after each durable phase.
    pub fn consolidate_with_hook(
        &self,
        request: crate::coordinator::consolidate::DeactivateConsolidation<'_>,
        hook: impl FnMut(
            crate::coordinator::consolidate::ConsolidationPhase,
        ) -> Result<(), MutableError>,
    ) -> Result<MutableRegistration, crate::catalog::CatalogError> {
        if !self.catalog_bound {
            return Err(crate::catalog::CatalogError::InvalidSource);
        }
        crate::mutable::consolidation::deactivate(
            self.catalog
                .as_ref()
                .ok_or(crate::catalog::CatalogError::InvalidSource)?,
            request,
            hook,
        )
    }

    /// Publish a replacement and delete its exact configured mutable sources.
    pub fn consolidate_delete(
        &self,
        request: crate::coordinator::consolidate::DeleteConsolidation<'_>,
    ) -> Result<MutableRegistration, crate::catalog::CatalogError> {
        self.consolidate_delete_with_hook(request, |_| Ok(()))
    }

    /// Delete consolidation with callbacks after durable transaction boundaries.
    pub fn consolidate_delete_with_hook(
        &self,
        request: crate::coordinator::consolidate::DeleteConsolidation<'_>,
        hook: impl FnMut(
            crate::coordinator::consolidate::DeleteConsolidationEvent,
        ) -> Result<(), MutableError>,
    ) -> Result<MutableRegistration, crate::catalog::CatalogError> {
        if !self.catalog_bound {
            return Err(crate::catalog::CatalogError::InvalidSource);
        }
        crate::mutable::consolidation::delete_sources(
            self.catalog
                .as_ref()
                .ok_or(crate::catalog::CatalogError::InvalidSource)?,
            request,
            hook,
        )
    }

    /// Register a validated authored workflow with an explicit activation state.
    pub fn register(
        &self,
        workflow_id: &str,
        source: &Path,
        activation: Option<ActivationRecord>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableRegistration, MutableError> {
        if !self.catalog_bound {
            return Err(MutableError::Invalid);
        }
        self.registry
            .register(workflow_id, source, activation, active)
    }

    /// Replace a configured mutable workflow when its raw definition revision matches.
    pub fn update(
        &self,
        query: &crate::catalog::WorkflowQuery,
        expected_revision: &str,
        source: &Path,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableRegistration, crate::catalog::CatalogError> {
        use crate::catalog::{CatalogError, CatalogSource};

        if !self.catalog_bound {
            return Err(CatalogError::InvalidSource);
        }
        let catalog = self.catalog.as_ref().ok_or(CatalogError::InvalidSource)?;
        let session = catalog.optional_session()?;
        let entry = catalog.resolve_locked(session.as_ref(), query)?;
        if !entry.mutable || entry.source != CatalogSource::Mutable {
            return Err(CatalogError::InvalidSource);
        }
        let session = session.as_ref().ok_or(CatalogError::InvalidSource)?;
        if entry.candidate.origin_id != session.owner.origin(&entry.workflow_id) {
            return Err(CatalogError::InvalidSource);
        }
        Ok(session.owner.update_directory_locked(
            session,
            &entry.workflow_id,
            entry.directory_identity(),
            expected_revision,
            source,
            active,
        )?)
    }

    /// Publish a definition only when the caller's raw-byte revision matches.
    pub fn update_definition(
        &self,
        workflow_id: &str,
        expected_revision: &str,
        replacement: &[u8],
        active: &impl Fn(&str) -> bool,
    ) -> Result<String, MutableError> {
        if !self.catalog_bound {
            return Err(MutableError::Invalid);
        }
        self.registry
            .update_bundle_definition(workflow_id, expected_revision, active, &|_, _| {
                Ok(replacement.to_vec())
            })
    }
}

impl RegistryService {
    fn configured_catalog(&self) -> Result<&Catalog, CatalogError> {
        if !self.catalog_bound {
            return Err(CatalogError::InvalidSource);
        }
        self.catalog.as_deref().ok_or(CatalogError::InvalidSource)
    }

    /// List configured sources using normal registry discovery.
    pub fn list(&self) -> Result<Vec<CatalogEntry>, CatalogError> {
        self.configured_catalog()?.list()
    }

    pub(crate) fn list_user_mutable(
        &self,
    ) -> Result<Vec<(CatalogEntry, Option<String>)>, CatalogError> {
        let catalog = self.configured_catalog()?;
        let session = catalog.optional_session()?;
        catalog.mutable_list_locked(session.as_ref())
    }

    fn with_user_mutable<T>(
        &self,
        query: &WorkflowQuery,
        body: impl FnOnce(&CatalogSession<'_>, CatalogEntry) -> Result<T, CatalogError>,
    ) -> Result<T, CatalogError> {
        let catalog = self.configured_catalog()?;
        let session = catalog
            .optional_session()?
            .ok_or(CatalogError::InvalidSource)?;
        let entry = catalog.resolve_mutable_locked(&session, query)?;
        body(&session, entry)
    }

    /// Read the exact user mutable definition from the pinned registry.
    pub(crate) fn fetch_user_mutable(
        &self,
        query: &WorkflowQuery,
    ) -> Result<(CatalogEntry, Vec<u8>), CatalogError> {
        self.with_user_mutable(query, |session, entry| {
            let root = session.registry.open_dir(&entry.workflow_id)?;
            let identity = entry.directory_identity();
            if root.identity() != identity {
                return Err(MutableError::RegistryConflict.into());
            }
            let bytes = root.read_file("workflow.json", 512 * 1024)?;
            let definition: noko_workflow::model::AuthoredWorkflow =
                serde_json::from_slice(&bytes)?;
            if definition.id.as_str() != entry.workflow_id
                || session.registry.open_dir(&entry.workflow_id)?.identity() != identity
            {
                return Err(MutableError::RegistryConflict.into());
            }
            Ok((entry, bytes))
        })
    }

    /// Register a new user mutable workflow from inline JSON in a private staging directory.
    pub fn register_inline(
        &self,
        definition: &[u8],
        activation: Option<ActivationRecord>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableRegistration, CatalogError> {
        use crate::activation::OriginId;
        if definition.len() > 512 * 1024 {
            return Err(MutableError::Invalid.into());
        }
        let authored: noko_workflow::model::AuthoredWorkflow = serde_json::from_slice(definition)?;
        let id = authored.id.as_str();
        crate::mutable::validate_workflow_id(id).map_err(|_| MutableError::Invalid)?;
        let catalog = self.configured_catalog()?;
        let session = catalog
            .optional_session()?
            .ok_or(CatalogError::InvalidSource)?;
        let state = session.activation_guard()?;
        let origin = session.lock_origin(&state, id)?;
        let allowed = |id: &str| {
            active(id)
                && state
                    .is_active(&OriginId(session.owner.origin(id)))
                    .unwrap_or(false)
        };
        let detached = noko_dirtxn::pinfs::Detached::create(&std::env::temp_dir())?;
        let result = (|| {
            detached
                .root()
                .write_atomic("workflow.json", definition, 0o600)?;
            Ok(session.owner.register_locked(
                (&session, &state, &origin),
                id,
                &detached.root().stable_path()?,
                activation,
                &allowed,
                &|_| Ok(()),
            )?)
        })();
        // Registration is durable on success. The staging directory is private.
        let _ = detached.close();
        result
    }

    /// Edit an exact origin using its guarded detached definition snapshot.
    /// The transform runs inside the mutation locks and must not reenter the registry.
    pub fn update_definition_for_origin(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        active: &impl Fn(&str) -> bool,
        transform: &impl Fn(&[u8]) -> Result<Vec<u8>, MutableError>,
    ) -> Result<String, CatalogError> {
        self.with_user_mutable(query, |session, entry| {
            Ok(session.owner.update_configured_definition_locked(
                session,
                (
                    &entry.workflow_id,
                    entry.directory_identity(),
                    expected_revision,
                    !query.include_deactivated,
                ),
                active,
                &|current, _| transform(current),
            )?)
        })
    }

    /// Validate and publish a replacement from the exact admitted mutable source.
    ///
    /// The check runs while the registry mutation lock is held and must not reenter
    /// the registry. A successful return only describes this invocation; revision
    /// equality alone does not attribute a prior publication to an operation.
    pub fn update_definition_for_pin(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
        query: &WorkflowQuery,
        active: &impl Fn(&str) -> bool,
        check: &impl Fn(&crate::definition::document::Document) -> Result<Vec<u8>, MutableError>,
    ) -> Result<String, CatalogError> {
        self.with_user_mutable(query, |session, entry| {
            if entry.candidate.origin_id != pin.origin_id {
                return Err(MutableError::RevisionChangedBeforeLaunch.into());
            }
            let bundle = session.owner.open_locked(
                session,
                None,
                Some((
                    &pin.origin_id,
                    &pin.mutable_registry_digest,
                    &pin.definition_revision,
                )),
                active,
            )?;
            let document = crate::definition::document::Document::from_bundle(&bundle.bundle)
                .map_err(|_| CatalogError::InvalidSource)?;
            let source = document
                .authored_files
                .get("workflow.json")
                .ok_or(CatalogError::InvalidSource)?;
            Ok(session.owner.update_configured_definition_locked(
                session,
                (
                    &entry.workflow_id,
                    entry.directory_identity(),
                    &pin.definition_revision,
                    !query.include_deactivated,
                ),
                active,
                &|current, _| {
                    if current != source.as_bytes() {
                        return Err(MutableError::RevisionChangedBeforeLaunch);
                    }
                    check(&document)
                },
            )?)
        })
    }

    /// Read an operation's durable publication receipt after recovering pending journals.
    /// `None` means not published only when this call succeeds.
    pub fn pin_receipt(
        &self,
        operation: &crate::mutable::PinOperation,
    ) -> Result<Option<crate::mutable::PinReceipt>, CatalogError> {
        self.configured_catalog()?.pin_receipt(operation)
    }

    /// Retire a receipt after its consumer has durably recorded the outcome.
    pub fn retire_pin_receipt(
        &self,
        operation: &crate::mutable::PinOperation,
    ) -> Result<(), CatalogError> {
        let catalog = self.configured_catalog()?;
        let session = catalog
            .optional_session()?
            .ok_or(CatalogError::InvalidSource)?;
        Ok(crate::mutable::pin_receipt::retire(
            &session.state,
            operation,
        )?)
    }

    /// Publish a pinned update and return its durable operation-specific receipt.
    pub fn update_definition_for_pin_with_receipt(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
        operation: &crate::mutable::PinOperation,
        query: &WorkflowQuery,
        active: &impl Fn(&str) -> bool,
        check: &impl Fn(&crate::definition::document::Document) -> Result<Vec<u8>, MutableError>,
    ) -> Result<crate::mutable::PinReceipt, CatalogError> {
        self.update_definition_for_pin_with_receipt_fenced(
            pin,
            operation,
            query,
            active,
            check,
            &|_, _| Ok(()),
        )
    }

    /// Publish a pinned update after an operation-specific authority fence succeeds.
    ///
    /// The fence runs under registry locks immediately before publication; it must not
    /// reenter the registry. A denial discards the prepared transaction.
    pub fn update_definition_for_pin_with_receipt_fenced(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
        operation: &crate::mutable::PinOperation,
        query: &WorkflowQuery,
        active: &impl Fn(&str) -> bool,
        check: &impl Fn(&crate::definition::document::Document) -> Result<Vec<u8>, MutableError>,
        fence: &dyn Fn(&str, &crate::mutable::PinOperation) -> Result<(), MutableError>,
    ) -> Result<crate::mutable::PinReceipt, CatalogError> {
        self.update_definition_for_pin_with_receipt_hooks(
            pin,
            operation,
            query,
            active,
            check,
            fence,
            &|_| Ok(()),
        )
    }

    #[cfg(test)]
    fn update_definition_for_pin_with_receipt_hook(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
        operation: &crate::mutable::PinOperation,
        query: &WorkflowQuery,
        active: &impl Fn(&str) -> bool,
        check: &impl Fn(&crate::definition::document::Document) -> Result<Vec<u8>, MutableError>,
        hook: &impl Fn(crate::mutable::MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<crate::mutable::PinReceipt, CatalogError> {
        self.update_definition_for_pin_with_receipt_hooks(
            pin,
            operation,
            query,
            active,
            check,
            &|_, _| Ok(()),
            hook,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn update_definition_for_pin_with_receipt_hooks(
        &self,
        pin: &noko_workflow::model::WorkflowSourcePin,
        operation: &crate::mutable::PinOperation,
        query: &WorkflowQuery,
        active: &impl Fn(&str) -> bool,
        check: &impl Fn(&crate::definition::document::Document) -> Result<Vec<u8>, MutableError>,
        fence: &dyn Fn(&str, &crate::mutable::PinOperation) -> Result<(), MutableError>,
        hook: &impl Fn(crate::mutable::MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<crate::mutable::PinReceipt, CatalogError> {
        if operation.origin_id != pin.origin_id
            || operation.base_revision != pin.definition_revision
            || operation.base_registry_digest != pin.mutable_registry_digest
        {
            return Err(MutableError::OperationConflict.into());
        }
        let catalog = self.configured_catalog()?;
        let session = catalog
            .optional_session()?
            .ok_or(CatalogError::InvalidSource)?;
        if let Some(receipt) = crate::mutable::pin_receipt::read(&session.state, operation)? {
            return Ok(receipt);
        }
        let entry = catalog.resolve_mutable_locked(&session, query)?;
        if entry.candidate.origin_id != pin.origin_id {
            return Err(MutableError::RevisionChangedBeforeLaunch.into());
        }
        let bundle = session.owner.open_locked(
            &session,
            None,
            Some((
                &pin.origin_id,
                &pin.mutable_registry_digest,
                &pin.definition_revision,
            )),
            active,
        )?;
        let document = crate::definition::document::Document::from_bundle(&bundle.bundle)
            .map_err(|_| CatalogError::InvalidSource)?;
        let source = document
            .authored_files
            .get("workflow.json")
            .ok_or(CatalogError::InvalidSource)?;
        session.owner.update_pinned_definition_locked(
            &session,
            (
                &entry.workflow_id,
                entry.directory_identity(),
                &pin.definition_revision,
                !query.include_deactivated,
            ),
            active,
            &|current, _| {
                if current != source.as_bytes() {
                    return Err(MutableError::RevisionChangedBeforeLaunch);
                }
                check(&document)
            },
            operation,
            fence,
            hook,
        )?;
        crate::mutable::pin_receipt::read(&session.state, operation)?
            .ok_or(MutableError::RecoveryRequired.into())
    }

    /// Remove an exact user mutable workflow at its expected raw revision.
    pub fn delete_for_origin(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
    ) -> Result<MutableRegistration, CatalogError> {
        self.with_user_mutable(query, |session, entry| {
            session.owner.delete_configured_locked(
                session,
                (
                    &entry.workflow_id,
                    entry.directory_identity(),
                    expected_revision,
                    !query.include_deactivated,
                ),
            )?;
            mutation_result(entry, expected_revision)
        })
    }

    /// Compare both raw definition revision and activation state under the mutation locks.
    pub fn set_activation_for_origin(
        &self,
        query: &WorkflowQuery,
        expected_revision: &str,
        expected_active: bool,
        activation: Option<ActivationRecord>,
    ) -> Result<MutableRegistration, CatalogError> {
        // Reactivation must be able to address an already deactivated origin.
        let query = WorkflowQuery {
            include_deactivated: true,
            ..query.clone()
        };
        self.with_user_mutable(&query, |session, entry| {
            session.owner.set_configured_activation_locked(
                session,
                (
                    &entry.workflow_id,
                    entry.directory_identity(),
                    expected_revision,
                ),
                expected_active,
                activation,
            )?;
            mutation_result(entry, expected_revision)
        })
    }
}

fn mutation_result(
    entry: CatalogEntry,
    revision: &str,
) -> Result<MutableRegistration, CatalogError> {
    Ok(MutableRegistration {
        workflow_id: noko_workflow::model::WorkflowId::new(&entry.workflow_id)
            .map_err(|_| MutableError::Invalid)?,
        origin_id: entry.candidate.origin_id,
        definition_revision: revision.into(),
    })
}
