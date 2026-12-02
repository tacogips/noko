//! Owner-bound catalog lookup for external fanout callees.
//!
//! Admission prepares each callee through the parent's complete composition
//! stack before launching. The synchronous resolver returns only an exact
//! prepared definition; it cannot construct capabilities on demand. Direct-path
//! and definition-dir references use their selected directory as project root.
//! Catalog scopes without an owner binding are denied rather than inferred.
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};

use noko_graphql::execution::ExecutionPrincipal;
use noko_registry::catalog::{
    Catalog, CatalogError, CatalogScope, ResolveError, WorkflowQuery, WorkflowScope,
};
use noko_runner::{
    preflight::ValidatedRun,
    runner::{
        execution::StepExecutionDriver,
        fanout::external::{
            CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
        },
    },
};
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, PluginCatalog, ResolvedPluginAction, ValidationContext},
};

type CalleeKey = (String, String, String, String);
pub(crate) type PreparedDrivers = BTreeMap<CalleeKey, Arc<dyn StepExecutionDriver>>;

fn pin_key(pin: &noko_session::PinnedCallee) -> CalleeKey {
    (
        pin.workflow_id.as_str().to_owned(),
        pin.definition_digest.clone(),
        pin.authority.clone(),
        pin.entry_step_id.as_str().to_owned(),
    )
}

pub(crate) struct CatalogCalleeResolver {
    pub catalog: Arc<Catalog>,
    pub owner: ExecutionPrincipal,
    pub plugin_catalog: PluginCatalog,
    pub actions: Vec<ResolvedPluginAction>,
    pub prepared: Mutex<PreparedDrivers>,
}

fn catalog_error(error: CatalogError) -> CalleeResolutionError {
    match error {
        CatalogError::Resolve(ResolveError::NotFound | ResolveError::WorkflowDeactivated) => {
            CalleeResolutionError::Unknown
        }
        other => CalleeResolutionError::Invalid(other.to_string()),
    }
}

// Catalog entries carry scope, not an individual owner identity. The CLI's
// in-process owner is authorized for its project catalog only; fail closed for
// user-scoped entries until they carry an owner binding.
fn visible_to_owner(owner_id: &str, trusted: bool, scope: CatalogScope) -> bool {
    trusted
        && owner_id == ExecutionPrincipal::local_host_owner().id()
        && scope == CatalogScope::Project
}

impl ExternalCalleeResolver for CatalogCalleeResolver {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        if !self.owner.locally_trusted()
            || self.owner.id() != ExecutionPrincipal::local_host_owner().id()
        {
            return Err(CalleeResolutionError::Unauthorized);
        }
        let query = WorkflowQuery {
            name: request.callee_workflow_id.as_str().to_owned(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        };
        let (selected, _) = self.catalog.fetch(&query).map_err(catalog_error)?;
        if !visible_to_owner(
            self.owner.id(),
            self.owner.locally_trusted(),
            selected.scope,
        ) {
            return Err(CalleeResolutionError::Unauthorized);
        }
        if selected.workflow_id != request.callee_workflow_id.as_str() {
            return Err(CalleeResolutionError::Unknown);
        }
        let pinned_query = WorkflowQuery {
            origin_id: Some(selected.candidate.origin_id.clone()),
            ..query
        };
        let (entry, bundle) = self
            .catalog
            .load_resolved(&pinned_query)
            .map_err(catalog_error)?;
        if !visible_to_owner(self.owner.id(), self.owner.locally_trusted(), entry.scope) {
            return Err(CalleeResolutionError::Unauthorized);
        }
        if entry.workflow_id != selected.workflow_id
            || entry.scope != selected.scope
            || entry.candidate.origin_id != selected.candidate.origin_id
        {
            return Err(CalleeResolutionError::Invalid(
                "catalog selection changed".into(),
            ));
        }
        let mut definition = WorkflowDefinition::materialize(bundle.workflow)
            .map_err(|e| CalleeResolutionError::Invalid(e.to_string()))?;
        if let Some(source) = bundle.source_pin {
            definition = definition.with_source_pin(source);
        }
        if let Some(lease) = bundle.pinned_execution {
            definition = definition.with_execution_lease(lease);
        }
        Ok(CalleeDefinition {
            definition,
            payloads: bundle.node_payloads,
            authority: format!("{:?}:{}", entry.scope, entry.candidate.origin_id),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.plugin_catalog,
            actions: &self.actions,
        }
    }
    fn driver(
        &self,
        _run: &ValidatedRun,
        _payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        Err(CalleeResolutionError::Unauthorized)
    }
    fn driver_for_pin(
        &self,
        pin: &noko_session::PinnedCallee,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        if pin.workflow_id != run.workflow.definition.authored().id
            || pin.definition_digest
                != noko_runner::runner::fanout::external::callee_digest(
                    &run.workflow.definition,
                    payloads,
                )
        {
            return Err(CalleeResolutionError::Unauthorized);
        }
        self.prepared
            .lock()
            .map_err(|_| CalleeResolutionError::Unauthorized)?
            .get(&pin_key(pin))
            .cloned()
            .ok_or(CalleeResolutionError::Unauthorized)
    }
}

/// Inputs retained to build callee stacks with the same composition as the caller.
pub(super) struct CalleePreparer {
    pub context: crate::composition::Composition,
    pub working_dir: std::path::PathBuf,
    pub store: crate::composition::session_store::LocalSessionStore,
    pub artifact_root: std::path::PathBuf,
    pub scenario: Option<std::path::PathBuf>,
    pub actions: Vec<ResolvedPluginAction>,
    pub extra_plugins: Vec<String>,
    pub overrides: super::host_overrides::HostOverrides,
    pub resolver: Arc<CatalogCalleeResolver>,
}

impl CalleePreparer {
    /// A launch owns its resolver and prepared map; concurrent launches never
    /// replace the drivers already admitted for another execution.
    pub async fn fork(
        &self,
        name: &str,
    ) -> Result<super::provider::LocalExecution, noko_graphql::execution::ExecutionRejection> {
        let reject = |message: String| noko_graphql::execution::ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message,
        };
        let (entry, _) = self
            .resolver
            .catalog
            .fetch(&WorkflowQuery {
                name: name.to_owned(),
                scope: WorkflowScope::Auto,
                origin_id: None,
                include_deactivated: false,
            })
            .map_err(|e| reject(e.to_string()))?;
        let id = noko_workflow::model::WorkflowId::new(&entry.workflow_id)
            .map_err(|e| reject(e.to_string()))?;
        let selected = super::resolve::ResolvedCatalog {
            catalog: self.resolver.catalog.clone(),
            name: name.to_owned(),
            origin: entry.candidate.origin_id,
            id,
        };
        let extra: Vec<&str> = self.extra_plugins.iter().map(String::as_str).collect();
        let (execution, _, _) = Box::pin(super::build::build_with_actions(
            &self.context,
            super::build::LocalExecutionConfig {
                working_dir: self.working_dir.clone(),
                store: crate::composition::session_store::LocalSessionStore {
                    store: self.store.store.clone(),
                    locks: self.store.locks.clone(),
                },
                artifact_root: self.artifact_root.clone(),
                scenario: self.scenario.clone(),
                workflow_ref: super::resolve::WorkflowRef::Registered(name.to_owned()),
                scope: WorkflowScope::Auto,
            },
            self.actions.clone(),
            &extra,
            &self.overrides,
            Some(selected),
        ))
        .await
        .map_err(|e| reject(e.to_string()))?;
        Ok(execution)
    }

    pub async fn prepare(
        &self,
        workflow: &WorkflowDefinition,
    ) -> Result<(), noko_graphql::execution::ExecutionRejection> {
        self.prepare_with_mode(workflow, false).await
    }

    pub async fn prepare_resume(
        &self,
        workflow: &WorkflowDefinition,
    ) -> Result<(), noko_graphql::execution::ExecutionRejection> {
        self.prepare_with_mode(workflow, true).await
    }

    async fn prepare_with_mode(
        &self,
        workflow: &WorkflowDefinition,
        best_effort: bool,
    ) -> Result<(), noko_graphql::execution::ExecutionRejection> {
        use noko_graphql::execution::ExecutionRejection;
        use noko_workflow::model::TransitionTarget;
        let reject = |message: String| ExecutionRejection {
            code: "INVALID_EXECUTION".into(),
            message,
        };
        let mut prepared = PreparedDrivers::new();
        for transition in workflow.transitions() {
            let TransitionTarget::Fanout {
                external_workflow_id: Some(id),
                target_step_id,
                ..
            } = &transition.target
            else {
                continue;
            };
            let result: Result<_, ExecutionRejection> = async {
                let callee = self
                    .resolver
                    .resolve(&CalleeRequest {
                        caller_workflow_id: &workflow.authored().id,
                        parent_session_id: None,
                        callee_workflow_id: id,
                    })
                    .map_err(|e| reject(format!("external callee admission failed: {e}")))?;
                let (selected, _) = self
                    .resolver
                    .catalog
                    .fetch(&WorkflowQuery {
                        name: id.as_str().to_owned(),
                        scope: WorkflowScope::Auto,
                        origin_id: None,
                        include_deactivated: false,
                    })
                    .map_err(|e| reject(format!("external callee admission failed: {e}")))?;
                let selected = super::resolve::ResolvedCatalog {
                    catalog: self.resolver.catalog.clone(),
                    name: id.as_str().to_owned(),
                    origin: selected.candidate.origin_id,
                    id: id.clone(),
                };
                let extra: Vec<&str> = self.extra_plugins.iter().map(String::as_str).collect();
                let (execution, name, _) = Box::pin(super::build::build_with_actions(
                    &self.context,
                    super::build::LocalExecutionConfig {
                        working_dir: self.working_dir.clone(),
                        store: crate::composition::session_store::LocalSessionStore {
                            store: self.store.store.clone(),
                            locks: self.store.locks.clone(),
                        },
                        artifact_root: self.artifact_root.clone(),
                        scenario: self.scenario.clone(),
                        workflow_ref: super::resolve::WorkflowRef::Registered(
                            id.as_str().to_owned(),
                        ),
                        scope: WorkflowScope::Auto,
                    },
                    self.actions.clone(),
                    &extra,
                    &self.overrides,
                    Some(selected),
                ))
                .await
                .map_err(|e| reject(format!("external callee admission failed: {e}")))?;
                let trusted = execution.factory.resolve(&name, None)?;
                let expected = noko_runner::runner::fanout::external::callee_digest(
                    &callee.definition,
                    &callee.payloads,
                );
                if expected
                    != noko_runner::runner::fanout::external::callee_digest(
                        &trusted.definition,
                        &trusted.payloads,
                    )
                {
                    return Err(reject(
                        "external callee admission failed: catalog selection changed".into(),
                    ));
                }
                let validated = noko_workflow::validate::DefaultValidator
                    .validate_with_payloads(
                        trusted.definition,
                        &trusted.payloads,
                        &ValidationContext {
                            catalog: &trusted.catalog,
                            actions: &trusted.actions,
                        },
                    )
                    .map_err(|_| {
                        reject("external callee admission failed: invalid workflow".into())
                    })?;
                let owner = self.resolver.owner.owner()?;
                let mut driver =
                    execution
                        .factory
                        .driver_for_owner(&validated, &trusted.payloads, &owner)?;
                driver.output = Arc::new(
                    noko_runner::runner::local_routes::LocalRoutePublisher::new(
                        Arc::new(validated),
                        &trusted.payloads,
                    )
                    .map_err(|e| reject(e.to_string()))?,
                );
                let pin = noko_session::PinnedCallee {
                    workflow_id: id.clone(),
                    definition_digest: expected,
                    authority: callee.authority,
                    entry_step_id: target_step_id.clone(),
                };
                Ok((
                    pin_key(&pin),
                    Arc::new(driver) as Arc<dyn StepExecutionDriver>,
                ))
            }
            .await;
            match result {
                Ok((key, driver)) => {
                    prepared.insert(key, driver);
                }
                Err(error) if !best_effort => return Err(error),
                Err(_) => {}
            }
        }
        *self
            .resolver
            .prepared
            .lock()
            .map_err(|_| reject("external callee admission lock failed".into()))? = prepared;
        Ok(())
    }
}

#[cfg(test)]
#[path = "tests/external_callee_tests.rs"]
mod tests;
