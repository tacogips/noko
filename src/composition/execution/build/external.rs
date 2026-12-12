use super::*;

pub(crate) struct ExternalInputs<'a> {
    pub ctx: &'a Composition,
    pub sandbox_policy: Option<noko_sandbox::SandboxPolicy>,
    pub catalog: &'a Arc<noko_registry::catalog::Catalog>,
    pub allowed: &'a BTreeSet<PluginId>,
    pub actions: &'a [noko_workflow::validate::ResolvedPluginAction],
    pub working_dir: &'a std::path::Path,
    pub store: &'a LocalSessionStore,
    pub artifact_root: &'a std::path::Path,
    pub scenario_path: Option<PathBuf>,
    pub extra_plugins: &'a [&'a str],
    pub overrides: &'a HostOverrides,
}

pub(super) fn wrap_external_callees<D: StepExecutionDriver + 'static>(
    inputs: ExternalInputs<'_>,
    make_inner: impl FnOnce() -> Result<D, ExecutionRejection>,
) -> Result<(Arc<CalleePreparer>, Arc<dyn StepExecutionDriver>), BuildError> {
    wrap_external_callees_for_principal(inputs, ExecutionPrincipal::local_host_owner(), make_inner)
}

pub(super) fn wrap_external_callees_for_principal<D: StepExecutionDriver + 'static>(
    inputs: ExternalInputs<'_>,
    principal: ExecutionPrincipal,
    make_inner: impl FnOnce() -> Result<D, ExecutionRejection>,
) -> Result<(Arc<CalleePreparer>, Arc<dyn StepExecutionDriver>), BuildError> {
    let preparer = prepare_external_callees_for_principal(inputs, principal);
    let monitored: Arc<dyn StepExecutionDriver> = Arc::new(WithExternalCallees {
        inner: make_inner().map_err(BuildError::Rejected)?,
        resolver: preparer.resolver.clone(),
    });
    Ok((preparer, monitored))
}

pub(crate) fn prepare_external_callees_for_principal(
    inputs: ExternalInputs<'_>,
    principal: ExecutionPrincipal,
) -> Arc<CalleePreparer> {
    let ExternalInputs {
        ctx,
        sandbox_policy,
        catalog,
        allowed,
        actions,
        working_dir,
        store,
        artifact_root,
        scenario_path,
        extra_plugins,
        overrides,
    } = inputs;
    let callee_resolver = Arc::new(CatalogCalleeResolver {
        catalog: catalog.clone(),
        owner: principal,
        plugin_catalog: PluginCatalog {
            allowed: allowed.clone(),
        },
        actions: actions.to_vec(),
        prepared: std::sync::Mutex::new(Default::default()),
    });
    Arc::new(CalleePreparer {
        context: overlay_composition(ctx, &HostOverrides::default()),
        sandbox_policy,
        working_dir: working_dir.to_owned(),
        store: LocalSessionStore {
            store: store.store.clone(),
            locks: store.locks.clone(),
            database_path: store.database_path.clone(),
        },
        artifact_root: artifact_root.to_owned(),
        scenario: scenario_path,
        actions: actions.to_vec(),
        extra_plugins: extra_plugins.iter().map(|s| (*s).to_owned()).collect(),
        overrides: {
            let mut callee_overrides = overrides.clone();
            callee_overrides.inbound = None;
            callee_overrides
        },
        resolver: callee_resolver,
    })
}
