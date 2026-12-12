//! Owner-bound catalog lookup for external fanout callees.
//!
//! Admission prepares each callee through the parent's complete composition
//! stack before launching. The synchronous resolver returns only an exact
//! prepared definition; it cannot construct capabilities on demand. Direct-path
//! and definition-dir references use their selected directory as project root.
//! Legacy user-scope entries are bound only by the trusted local owner.
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    sync::{Arc, Mutex, Weak},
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

fn visible_to_owner(
    owner_id: &str,
    trusted: bool,
    scope: CatalogScope,
    entry_owner: Option<&str>,
) -> bool {
    match scope {
        CatalogScope::Project => trusted && owner_id == ExecutionPrincipal::local_host_owner().id(),
        CatalogScope::User => entry_owner == Some(owner_id),
    }
}

/// The catalog that holds a callee, and the name it selects it by.
struct Selection {
    catalog: Arc<Catalog>,
    name: String,
    entry: noko_registry::catalog::CatalogEntry,
}

fn by_name(name: &str) -> WorkflowQuery {
    WorkflowQuery {
        name: name.to_owned(),
        scope: WorkflowScope::Auto,
        origin_id: None,
        include_deactivated: false,
    }
}

impl CatalogCalleeResolver {
    /// Riela's callee order; see [`Catalog::select_callee`]. The entry bytes are
    /// read once so that an unreadable selection is refused before authorization.
    fn select(&self, name: &str) -> Result<Selection, CatalogError> {
        let (installed, entry) = self.catalog.select_callee(name)?;
        let (catalog, name) = match installed {
            Some(catalog) => (Arc::new(catalog), entry.candidate.workflow_name.clone()),
            None => (self.catalog.clone(), name.to_owned()),
        };
        let (entry, _) = catalog.fetch(&WorkflowQuery {
            origin_id: Some(entry.candidate.origin_id),
            ..by_name(&name)
        })?;
        Ok(Selection {
            catalog,
            name,
            entry,
        })
    }

    fn authorize_entry(
        &self,
        entry: &noko_registry::catalog::CatalogEntry,
        definition_digest: Option<&str>,
    ) -> Result<(), CalleeResolutionError> {
        let local = self.owner.locally_trusted()
            && self.owner.id() == ExecutionPrincipal::local_host_owner().id();
        let store = self.catalog.owner_store();
        let binding = if entry.scope == CatalogScope::User {
            let existing = store
                .owner(&entry.candidate.origin_id)
                .map_err(|error| CalleeResolutionError::Invalid(error.to_string()))?;
            match (existing, definition_digest) {
                (None, Some(digest)) if local => Some(
                    store
                        .bind_owner(&entry.candidate.origin_id, self.owner.id(), digest)
                        .map_err(|error| CalleeResolutionError::Invalid(error.to_string()))?,
                ),
                (other, _) => other,
            }
        } else {
            None
        };
        if entry.scope == CatalogScope::User
            && local
            && binding.is_none()
            && definition_digest.is_none()
        {
            return Ok(());
        }
        if visible_to_owner(
            self.owner.id(),
            self.owner.locally_trusted(),
            entry.scope,
            binding.as_ref().map(|value| value.principal_id.as_str()),
        ) {
            Ok(())
        } else {
            Err(CalleeResolutionError::Unauthorized)
        }
    }
}

impl ExternalCalleeResolver for CatalogCalleeResolver {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        let Selection {
            catalog,
            name,
            entry: selected,
        } = self
            .select(request.callee_workflow_id.as_str())
            .map_err(catalog_error)?;
        self.authorize_entry(&selected, None)?;
        if selected.workflow_id != request.callee_workflow_id.as_str() {
            return Err(CalleeResolutionError::Unknown);
        }
        let pinned_query = WorkflowQuery {
            origin_id: Some(selected.candidate.origin_id.clone()),
            ..by_name(&name)
        };
        let (entry, bundle) = catalog
            .load_resolved(&pinned_query)
            .map_err(catalog_error)?;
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
        let digest = noko_runner::runner::fanout::external::callee_digest(
            &definition,
            &bundle.node_payloads,
        );
        self.authorize_entry(&entry, Some(&digest))?;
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

// Nested drivers retain only a weak link to the request resolver: its prepared
// map owns those drivers, so a strong link would create a reference cycle.
struct NestedResolver {
    parent: Weak<CatalogCalleeResolver>,
    plugin_catalog: PluginCatalog,
    actions: Vec<ResolvedPluginAction>,
}

impl ExternalCalleeResolver for NestedResolver {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        self.parent
            .upgrade()
            .ok_or(CalleeResolutionError::Unauthorized)?
            .resolve(request)
    }

    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.plugin_catalog,
            actions: &self.actions,
        }
    }

    fn driver(
        &self,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        self.parent
            .upgrade()
            .ok_or(CalleeResolutionError::Unauthorized)?
            .driver(run, payloads)
    }

    fn driver_for_pin(
        &self,
        pin: &noko_session::PinnedCallee,
        run: &ValidatedRun,
        payloads: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        self.parent
            .upgrade()
            .ok_or(CalleeResolutionError::Unauthorized)?
            .driver_for_pin(pin, run, payloads)
    }
}

/// Inputs retained to build callee stacks with the same composition as the caller.
pub(crate) struct CalleePreparer {
    pub context: crate::composition::Composition,
    pub sandbox_policy: Option<noko_sandbox::SandboxPolicy>,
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
        let Selection {
            catalog,
            name,
            entry,
        } = self
            .resolver
            .select(name)
            .map_err(|e| reject(e.to_string()))?;
        let name = name.as_str();
        let id = noko_workflow::model::WorkflowId::new(&entry.workflow_id)
            .map_err(|e| reject(e.to_string()))?;
        let selected = super::resolve::ResolvedCatalog {
            catalog,
            name: name.to_owned(),
            origin: entry.candidate.origin_id,
            id,
        };
        let extra: Vec<&str> = self.extra_plugins.iter().map(String::as_str).collect();
        let (execution, _, _) = Box::pin(super::build::build_with_actions(
            &self.context,
            super::build::LocalExecutionConfig {
                sandbox_policy: self.sandbox_policy.clone(),
                working_dir: self.working_dir.clone(),
                store: crate::composition::session_store::LocalSessionStore {
                    store: self.store.store.clone(),
                    locks: self.store.locks.clone(),
                    database_path: self.store.database_path.clone(),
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
        let mut queue = VecDeque::from([(workflow.clone(), 0_u32)]);
        let mut visited = BTreeSet::new();
        while let Some((workflow, depth)) = queue.pop_front() {
            if !visited.insert(workflow.authored().id.clone()) {
                continue;
            }
            for transition in workflow.transitions() {
                let (id, target_step_id, cross_workflow) = match &transition.target {
                    TransitionTarget::Fanout {
                        external_workflow_id: Some(id),
                        target_step_id,
                        ..
                    } => (id, target_step_id, false),
                    TransitionTarget::CrossWorkflow {
                        workflow_id,
                        entry_step_id: Some(entry_step_id),
                        ..
                    } => (workflow_id, entry_step_id, true),
                    _ => continue,
                };
                let result: Result<_, ExecutionRejection> = async {
                    let callee = self
                        .resolver
                        .resolve(&CalleeRequest {
                            caller_workflow_id: &workflow.authored().id,
                            parent_session_id: None,
                            callee_workflow_id: id,
                        })
                        .map_err(|error| match error {
                            CalleeResolutionError::Unauthorized => ExecutionRejection {
                                code: "external_callee_unauthorized".into(),
                                message: "external_callee_unauthorized".into(),
                            },
                            other => reject(format!("external callee admission failed: {other}")),
                        })?;
                    let selection = self
                        .resolver
                        .select(id.as_str())
                        .map_err(|e| reject(format!("external callee admission failed: {e}")))?;
                    let callee_name = selection.name.clone();
                    let selected = super::resolve::ResolvedCatalog {
                        catalog: selection.catalog,
                        name: selection.name,
                        origin: selection.entry.candidate.origin_id,
                        id: id.clone(),
                    };
                    let extra: Vec<&str> = self.extra_plugins.iter().map(String::as_str).collect();
                    let (execution, name, _) = Box::pin(super::build::build_with_actions(
                        &self.context,
                        super::build::LocalExecutionConfig {
                            sandbox_policy: self.sandbox_policy.clone(),
                            working_dir: self.working_dir.clone(),
                            store: crate::composition::session_store::LocalSessionStore {
                                store: self.store.store.clone(),
                                locks: self.store.locks.clone(),
                                database_path: self.store.database_path.clone(),
                            },
                            artifact_root: self.artifact_root.clone(),
                            scenario: self.scenario.clone(),
                            workflow_ref: super::resolve::WorkflowRef::Registered(callee_name),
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
                    // The provider creates the session before the runner admits
                    // the target, so a missing entry step must be refused here.
                    if cross_workflow
                        && !validated
                            .steps
                            .iter()
                            .any(|step| &step.step.id == target_step_id)
                    {
                        return Err(reject(
                            "external callee admission failed: external_callee_missing_entry"
                                .into(),
                        ));
                    }
                    let owner = self.resolver.owner.owner()?;
                    let mut driver = execution.factory.driver_for_owner(
                        &validated,
                        &trusted.payloads,
                        &owner,
                    )?;
                    driver.output = Arc::new(
                        noko_runner::runner::local_routes::LocalRoutePublisher::new(
                            Arc::new(validated),
                            &trusted.payloads,
                        )
                        .map_err(|e| reject(e.to_string()))?,
                    );
                    noko_server::work_execution::bind_callee_handover(&mut driver);
                    let driver = noko_runner::runner::fanout::external::WithExternalCallees {
                        inner: driver,
                        resolver: Arc::new(NestedResolver {
                            parent: Arc::downgrade(&self.resolver),
                            plugin_catalog: self.resolver.plugin_catalog.clone(),
                            actions: self.resolver.actions.clone(),
                        }),
                    };
                    let pin = noko_session::PinnedCallee {
                        workflow_id: id.clone(),
                        definition_digest: expected,
                        authority: callee.authority,
                        entry_step_id: target_step_id.clone(),
                    };
                    Ok((
                        pin_key(&pin),
                        Arc::new(driver) as Arc<dyn StepExecutionDriver>,
                        callee.definition,
                    ))
                }
                .await;
                match result {
                    Ok((key, driver, child)) => {
                        prepared.insert(key, driver);
                        // Admission follows both call kinds to this depth.
                        if depth + 1 < noko_session::MAX_CROSS_WORKFLOW_DEPTH {
                            queue.push_back((child, depth + 1));
                        }
                    }
                    // A run admits its whole callee graph before it creates a
                    // session; a resume leaves drift to the call that finds it.
                    Err(error) if !best_effort => {
                        return Err(error);
                    }
                    Err(_) => {}
                }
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
