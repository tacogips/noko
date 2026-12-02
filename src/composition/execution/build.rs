//! Construct local execution capabilities before creating a session.
use super::{
    container::{self, ContainerPrecheckError},
    external_callee::{CalleePreparer, CatalogCalleeResolver},
    host,
    host_overrides::HostOverrides,
    provider::LocalExecution,
    resolve::{self, ResolutionError, ResolvedCatalog, WorkflowRef},
    scenario, standalone_policy,
};
use crate::composition::{Composition, session_store::LocalSessionStore};
use noko_clock::{Clock, SystemClock};
use noko_graphql::execution::{DirectDriverRegistration, ExecutionPrincipal, ExecutionRejection};
use noko_registry::catalog::{CatalogError, WorkflowQuery, WorkflowScope};
use noko_runner::{
    dispatch::BackendEventReceipt,
    runner::{execution::StepExecutionDriver, fanout::external::WithExternalCallees},
};
use noko_sandbox::ContainerRegistry;
use noko_server::builtin_execution::{
    AgentRouteSource, InlineCatalogFactory, InlineDispatchPorts, LOCAL_DATA_BUILTINS,
    LocalHostConfig, ProviderControls, ServerNativeHost, SqliteBackendEventReceipt, UnroutedOutput,
    catalog_provider, default_builtin_ports,
};
use noko_workflow::{
    model::{NodeKind, PluginId, WorkflowDefinition},
    validate::PluginCatalog,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::Arc,
};

pub(crate) struct LocalExecutionConfig {
    pub working_dir: PathBuf,
    pub store: LocalSessionStore,
    pub artifact_root: PathBuf,
    pub scenario: Option<PathBuf>,
    pub workflow_ref: WorkflowRef,
    pub scope: WorkflowScope,
}
#[derive(Debug, thiserror::Error)]
pub(crate) enum BuildError {
    #[error("{0}")]
    Usage(String),
    #[error(transparent)]
    Container(#[from] ContainerPrecheckError),
    #[error("{0:?}")]
    Rejected(ExecutionRejection),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
}
fn rejected(message: impl Into<String>) -> BuildError {
    BuildError::Rejected(ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: message.into(),
    })
}
pub(crate) fn create_native_state(app_root: &std::path::Path) -> Result<tempfile::TempDir, String> {
    let base = app_root.join("native-state");
    noko_fsafe::ensure_private_dir(&base, &Default::default()).map_err(|e| e.to_string())?;
    let base = base.canonicalize().map_err(|e| e.to_string())?;
    let run = tempfile::Builder::new()
        .prefix("run-")
        .tempdir_in(base)
        .map_err(|e| e.to_string())?;
    for leaf in ["home", "tmp"] {
        noko_fsafe::ensure_private_dir(&run.path().join(leaf), &Default::default())
            .map_err(|e| e.to_string())?;
    }
    Ok(run)
}
pub(crate) async fn build(
    ctx: &Composition,
    config: LocalExecutionConfig,
) -> Result<LocalExecution, BuildError> {
    build_with_identity(ctx, config)
        .await
        .map(|(execution, _, _)| execution)
}

pub(crate) async fn build_with_identity(
    ctx: &Composition,
    config: LocalExecutionConfig,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    build_with_actions(
        ctx,
        config,
        Vec::new(),
        &[],
        &HostOverrides::default(),
        None,
    )
    .await
}

pub(crate) async fn build_with_overrides(
    ctx: &Composition,
    config: LocalExecutionConfig,
    overrides: &HostOverrides,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    build_with_actions(ctx, config, Vec::new(), &[], overrides, None).await
}

#[allow(dead_code)] // Used by the Work command integration.
pub(crate) async fn build_for_work(
    ctx: &Composition,
    config: LocalExecutionConfig,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    build_with_actions(
        ctx,
        config,
        Vec::new(),
        &["noko/handover-request"],
        &HostOverrides::default(),
        None,
    )
    .await
}

pub(super) fn overlay_composition(ctx: &Composition, overrides: &HostOverrides) -> Composition {
    let mut env = ctx.env.clone();
    env.extend(overrides.env.clone());
    Composition {
        env,
        home: ctx.home.clone(),
        cwd: ctx.cwd.clone(),
        app_root: ctx.app_root.clone(),
        executable: ctx.executable.clone(),
    }
}
pub(super) async fn build_with_actions(
    ctx: &Composition,
    config: LocalExecutionConfig,
    mut actions: Vec<noko_workflow::validate::ResolvedPluginAction>,
    extra_plugins: &[&str],
    overrides: &HostOverrides,
    selected: Option<ResolvedCatalog>,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    let overlaid = overlay_composition(ctx, overrides);
    let ctx = &overlaid;
    if overrides.agent_resume.is_some() && config.scenario.is_some() {
        return Err(rejected("agent resume cannot be used with a mock scenario"));
    }
    let working_dir = config
        .working_dir
        .canonicalize()
        .map_err(|e| BuildError::Usage(e.to_string()))?;
    noko_fsafe::ensure_private_dir(&ctx.app_root, &Default::default())
        .map_err(|e| BuildError::Usage(e.to_string()))?;
    let app_root = ctx
        .app_root
        .canonicalize()
        .map_err(|e| BuildError::Usage(e.to_string()))?;
    if app_root == std::path::Path::new("/") {
        return Err(BuildError::Usage("app root cannot be /".into()));
    }
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let selected_catalog = selected.is_some();
    let resolved = match selected {
        Some(selected) => selected,
        None => resolve::resolve(config.workflow_ref, &working_dir, &app_root, config.scope)?,
    };
    let ResolvedCatalog {
        catalog,
        name,
        origin,
        id,
    } = resolved;
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: name.clone(),
            origin_id: Some(origin.clone()),
            include_deactivated: false,
        })
        .map_err(|e| match e {
            CatalogError::Mutable(noko_registry::mutable::MutableError::WouldBlock) => {
                BuildError::Rejected(ExecutionRejection {
                    code: "EXECUTION_TEMPORARILY_UNAVAILABLE".into(),
                    message: "Workflow catalog is busy; retry execution".into(),
                })
            }
            other => BuildError::Resolution(ResolutionError::Catalog(other)),
        })?;
    let definition = WorkflowDefinition::materialize(bundle.workflow.clone())
        .map_err(|e| rejected(e.to_string()))?;
    // Inbound routing grants are deferred until a trusted provider exists.
    // Reject before catalog validation or plugin setup can obscure the reason.
    if overrides.inbound.is_some()
        && crate::composition::events_dispatch::requires_persona_router(&definition)
    {
        return Err(BuildError::Rejected(ExecutionRejection {
            code: "PERSONA_ROUTER_UNAVAILABLE".into(),
            message: "Inbound persona router authority is deferred".into(),
        }));
    }
    if overrides.serve_plugins.is_some() {
        let stores = host::plugin_stores(ctx, &working_dir)?;
        let refs: Vec<_> = stores.iter().map(Arc::as_ref).collect();
        let admission = host::plugin_admission().map_err(BuildError::Rejected)?;
        let resolver = noko_plugin::resolution::PluginResolver::new(&refs, &admission);
        let mut candidates_by_alias =
            BTreeMap::<String, Vec<(noko_workflow::validate::ResolvedPluginAction, bool)>>::new();
        let mut candidates_by_canonical = candidates_by_alias.clone();
        let mut failed_plugins = BTreeSet::new();
        for store in &stores {
            let snapshot = store.read().map_err(|e| BuildError::Usage(e.to_string()))?;
            for record in snapshot.records().filter(|record| record.enabled()) {
                let admitted = match noko_plugin::lifecycle::PluginLifecycle::new(store, &admission)
                    .admit_enabled(record.id())
                {
                    Ok(admitted) => admitted,
                    Err(error) => {
                        eprintln!("skipping plugin {}: {error}", record.id().as_str());
                        failed_plugins.insert(record.id().as_str().to_owned());
                        continue;
                    }
                };
                for action in admitted.manifest().actions() {
                    if let Some(workflow) = action.workflow_ids.first() {
                        let Some(executable) = admitted.action(&action.name) else {
                            return Err(rejected("Selected plugin could not be admitted"));
                        };
                        let resolved = noko_workflow::validate::ResolvedPluginAction {
                            canonical_id: PluginId::new(workflow)
                                .map_err(|e| BuildError::Usage(e.to_string()))?,
                            package_id: record.id().as_str().to_owned(),
                            action_name: action.name.clone(),
                            version: admitted.manifest().version().to_string(),
                            integrity_digest: admitted.manifest_digest().to_string(),
                            manifest_root: admitted.root_path().to_owned(),
                            entrypoint: executable.path().to_owned(),
                            enabled: true,
                        };
                        let binding_valid = noko_plugin::resolution::require_official_binding(
                            workflow,
                            record.id(),
                            action,
                        )
                        .is_ok();
                        for canonical in &action.workflow_ids {
                            let mut candidate = resolved.clone();
                            candidate.canonical_id = PluginId::new(canonical)
                                .map_err(|e| BuildError::Usage(e.to_string()))?;
                            let valid = noko_plugin::resolution::require_official_binding(
                                canonical,
                                record.id(),
                                action,
                            )
                            .is_ok();
                            candidates_by_canonical
                                .entry(canonical.clone())
                                .or_default()
                                .push((candidate, valid));
                        }
                        for alias in [
                            action.name.clone(),
                            format!("{}/{}", record.id().as_str(), action.name),
                        ] {
                            candidates_by_alias
                                .entry(alias)
                                .or_default()
                                .push((resolved.clone(), binding_valid));
                        }
                    }
                }
            }
            if store.read().map_err(|e| BuildError::Usage(e.to_string()))? != snapshot {
                return Err(rejected("Plugin registry changed during admission"));
            }
        }
        for node in definition
            .authored()
            .nodes
            .iter()
            .chain(&definition.authored().node_registry)
        {
            let plugin = match &node.kind {
                NodeKind::Plugin(plugin) => Some(plugin),
                NodeKind::Registry(registry) => registry.plugin.as_ref(),
                _ => None,
            };
            let Some(plugin) = plugin else { continue };
            let input = plugin.plugin_id.as_str();
            let candidates = if input.starts_with("noko/")
                || input.starts_with("riela/")
                || input.starts_with("vemna/")
            {
                &[][..]
            } else {
                candidates_by_alias
                    .get(input)
                    .map(Vec::as_slice)
                    .unwrap_or_default()
            };
            if failed_plugins.iter().any(|id| {
                input
                    .strip_prefix(id)
                    .is_some_and(|suffix| suffix.starts_with('/'))
            }) {
                return Err(rejected("Selected plugin could not be admitted"));
            }
            if candidates.len() > 1 {
                return Err(rejected("Ambiguous plugin action"));
            }
            if let Some((action, binding_valid)) = candidates.first() {
                if !binding_valid {
                    return Err(rejected("Official plugin binding mismatch"));
                }
                if !actions.iter().any(|existing| existing == action) {
                    actions.push(action.clone());
                }
                continue;
            }
            match resolver.resolve(input) {
                Ok(noko_plugin::resolution::ResolvedWorkflowAction::External(action)) => {
                    if actions
                        .iter()
                        .any(|existing| existing.canonical_id.as_str() == action.workflow_id())
                    {
                        continue;
                    }
                    actions.push(noko_workflow::validate::ResolvedPluginAction {
                        canonical_id: PluginId::new(action.workflow_id())
                            .map_err(|e| BuildError::Usage(e.to_string()))?,
                        package_id: action.plugin_id().as_str().to_owned(),
                        action_name: action.action_name().to_owned(),
                        version: action.version(),
                        integrity_digest: action.manifest_digest(),
                        manifest_root: action.plugin_root().to_owned(),
                        entrypoint: action.pinned_executable().to_owned(),
                        enabled: true,
                    });
                }
                Ok(noko_plugin::resolution::ResolvedWorkflowAction::Builtin(_)) => {}
                Err(noko_plugin::resolution::PluginResolutionError::RegistrationUnavailable)
                    if input.starts_with("noko/")
                        && candidates_by_canonical.contains_key(input) =>
                {
                    if noko_plugin::catalog::official_binding(input)
                        .is_some_and(|official| failed_plugins.contains(official.plugin_id))
                    {
                        return Err(rejected("Selected plugin could not be admitted"));
                    }
                    let matches = candidates_by_canonical
                        .get(input)
                        .map(Vec::as_slice)
                        .unwrap_or_default();
                    if matches.len() > 1 {
                        return Err(rejected("Ambiguous plugin action"));
                    }
                    if let Some((action, binding_valid)) = matches.first() {
                        if !binding_valid {
                            return Err(rejected("Official plugin binding mismatch"));
                        }
                        if !actions.iter().any(|existing| existing == action) {
                            actions.push(action.clone());
                        }
                    }
                }
                Err(
                    noko_plugin::resolution::PluginResolutionError::RegistrationUnavailable
                    | noko_plugin::resolution::PluginResolutionError::InvalidIdentifier,
                ) if !failed_plugins.is_empty() => {
                    return Err(rejected("Selected plugin could not be admitted"));
                }
                Err(
                    noko_plugin::resolution::PluginResolutionError::NotFound
                    | noko_plugin::resolution::PluginResolutionError::InvalidIdentifier,
                ) => {}
                Err(error) => return Err(BuildError::Usage(error.to_string())),
            }
        }
    }
    if !extra_plugins.contains(&"noko/handover-request")
        && definition
            .authored()
            .nodes
            .iter()
            .chain(&definition.authored().node_registry)
            .any(|node| {
                let plugin = match &node.kind {
                    NodeKind::Plugin(plugin) => Some(plugin),
                    NodeKind::Registry(registry) => registry.plugin.as_ref(),
                    _ => None,
                };
                plugin.is_some_and(|plugin| plugin.plugin_id.as_str() == "noko/handover-request")
            })
    {
        return Err(rejected("noko/handover-request requires Work execution"));
    }
    let mut inventory = host::container_inventory(ctx).await;
    let registry =
        ContainerRegistry::load(&app_root).map_err(|e| BuildError::Usage(e.to_string()))?;
    container::include_explicit_apple(ctx, &definition, &registry, &mut inventory, &ctx.env);
    // Node-file payloads carry their sandbox declarations separately from the
    // authored registry node. Check those declarations before provisioning too.
    let payload_nodes: Vec<_> = bundle
        .node_payloads
        .iter()
        .filter_map(|(id, payload)| {
            let kind = payload.get("nodeType")?.as_str()?;
            if !matches!(kind, "container" | "command") {
                return None;
            }
            let mut node = payload.as_object()?.clone();
            node.remove("nodeType");
            node.insert("id".into(), serde_json::json!(id.as_str()));
            node.insert("kind".into(), serde_json::json!(kind));
            Some(serde_json::Value::Object(node))
        })
        .collect();
    let payload_definition = if payload_nodes.is_empty() {
        None
    } else {
        let authored = serde_json::from_value(
            serde_json::json!({"id":"native-payload-check", "nodes":payload_nodes}),
        )
        .map_err(|_| rejected("Native node configuration is invalid"))?;
        Some(
            WorkflowDefinition::materialize(authored)
                .map_err(|_| rejected("Native node configuration is invalid"))?,
        )
    };
    if let Some(payload_definition) = &payload_definition {
        container::include_explicit_apple(
            ctx,
            payload_definition,
            &registry,
            &mut inventory,
            &ctx.env,
        );
    }
    let mut container_use = container::precheck(&definition, &registry, &inventory, &ctx.env)?;
    if let Some(payload_definition) = &payload_definition {
        container_use.apple |=
            container::precheck(payload_definition, &registry, &inventory, &ctx.env)?.apple;
    }
    let apple_admission = if container_use.apple {
        #[cfg(test)]
        let admission_runner: &dyn noko_procrun::ProcessRunner = overrides
            .native_test_runner
            .as_deref()
            .unwrap_or(&noko_procrun::SystemProcessRunner);
        #[cfg(not(test))]
        let admission_runner: &dyn noko_procrun::ProcessRunner = &noko_procrun::SystemProcessRunner;
        let result = crate::composition::apple::admission(
            ctx,
            admission_runner,
            tokio_util::sync::CancellationToken::new(),
        )
        .await;
        match result {
            Ok(Some(admission)) => Some(admission),
            Ok(None) => {
                return Err(ContainerPrecheckError::AppleNotAdmitted(
                    if cfg!(target_os = "macos") {
                        "not configured"
                    } else {
                        "unsupported host"
                    },
                )
                .into());
            }
            Err(crate::composition::apple::AppleConfigError::Malformed) => {
                return Err(
                    ContainerPrecheckError::AppleNotAdmitted("invalid configuration").into(),
                );
            }
            Err(crate::composition::apple::AppleConfigError::Verification(_)) => {
                return Err(ContainerPrecheckError::AppleNotAdmitted("verification failed").into());
            }
        }
    } else {
        None
    };
    let resume = overrides
        .agent_resume
        .as_ref()
        .map(|request| super::agent_resume::resolve(&config.store, request, &definition))
        .transpose()
        .map_err(rejected)?;
    let receipt: Arc<dyn BackendEventReceipt> =
        Arc::new(SqliteBackendEventReceipt::new(config.store.store.clone()));
    let scenario_path = config.scenario.clone();
    let (source, identity) = if let Some(path) = config.scenario {
        let (mut scenario, hash) = scenario::load(&path)?;
        let nodes: BTreeSet<String> = definition.authored().nodes.iter().chain(&definition.authored().node_registry).filter(|n| matches!(n.kind, NodeKind::Agent(_)) || matches!(&n.kind, NodeKind::Registry(r) if r.plugin.is_none() && bundle.node_payloads.get(&n.id).and_then(|p| p.get("nodeType")).and_then(|v| v.as_str()) == Some("agent"))).map(|n| n.id.as_str().to_owned()).collect();
        if selected_catalog {
            scenario.retain_nodes(&nodes);
        }
        scenario.ensure_covers(&nodes)?;
        let steps = definition
            .steps()
            .iter()
            .map(|s| (s.id.as_str().to_owned(), s.node_id.as_str().to_owned()))
            .collect();
        let driver = scenario
            .into_driver(steps)
            .map_err(|e| BuildError::Usage(e.into()))?;
        let hex = hash.iter().map(|b| format!("{b:02x}")).collect::<String>();
        (
            AgentRouteSource::Scenario(Arc::new(driver)),
            format!("noko-cli/scenario/{hex}"),
        )
    } else {
        (
            AgentRouteSource::Agents(host::agent_route_host(
                ctx,
                working_dir.clone(),
                clock.clone(),
                resume,
            )),
            "noko-cli/monitored/v1".into(),
        )
    };
    let source2 = source.clone();
    let clock2 = clock.clone();
    let receipt2 = receipt.clone();
    let allowed: BTreeSet<PluginId> = LOCAL_DATA_BUILTINS
        .iter()
        .chain(
            [
                "noko/typesafe-decision",
                "noko/cursor-sdk-worker",
                "noko/kiro-sdk-worker",
            ]
            .iter(),
        )
        .chain(extra_plugins.iter())
        .chain(
            overrides
                .inbound
                .is_some()
                .then_some("noko/chat-reply-worker")
                .iter(),
        )
        .map(|id| PluginId::new(*id).map_err(|e| BuildError::Usage(e.to_string())))
        .collect::<Result<_, _>>()?;
    let bindings: Vec<(String, String, String)> = actions
        .iter()
        .map(|action| {
            (
                action.canonical_id.as_str().to_owned(),
                action.package_id.clone(),
                action.action_name.clone(),
            )
        })
        .collect();
    let mut native_state = None;
    let mut nodes = if crate::composition::native_nodes::has_container_nodes(
        &definition,
        &bundle.node_payloads,
    ) {
        let state = create_native_state(&app_root).map_err(BuildError::Usage)?;
        let host_paths = noko_sandbox::HostPaths {
            app_root: app_root.clone(),
            owner_home: ctx.home.clone(),
            state_dir: state.path().to_owned(),
        };
        native_state = Some(state);
        let pool = Arc::new(
            noko_sandbox::AdmissionPool::new(
                &app_root.join("admission-pool"),
                2,
                std::time::Duration::from_secs(1),
                std::time::Duration::ZERO,
            )
            .map_err(|_| rejected("Native node configuration is invalid"))?,
        );
        let native_inputs = crate::composition::native_nodes::NativeNodeInputs {
            definition: &definition,
            payloads: &bundle.node_payloads,
            inventory: &inventory,
            registry: &registry,
            env: &ctx.env,
            host: &host_paths,
            pool,
            clock: clock.clone(),
            identity: "noko-cli",
            #[cfg(target_os = "linux")]
            linux_broker_nodes: overrides.linux_brokers.keys().cloned().collect(),
        };
        #[cfg(test)]
        let nodes = if let Some(runner) = &overrides.native_test_runner {
            crate::composition::native_nodes::provision_test(native_inputs, runner.clone())
        } else {
            crate::composition::native_nodes::provision(native_inputs)
        };
        #[cfg(not(test))]
        let nodes = crate::composition::native_nodes::provision(native_inputs);
        nodes.map_err(|error| match error {
            crate::composition::native_nodes::NativeNodeError::ContainerGuard => {
                BuildError::Container(ContainerPrecheckError::NativeNotAdmitted)
            }
            crate::composition::native_nodes::NativeNodeError::InvalidPayload => {
                rejected("Native node configuration is invalid")
            }
        })?
    } else {
        BTreeMap::new()
    };
    // Mount the workspace only when this node explicitly requests it read-only.
    for (id, node) in &mut nodes {
        let mounts = bundle
            .node_payloads
            .get(id)
            .and_then(|payload| payload.pointer("/sandbox/container/mounts"))
            .and_then(serde_json::Value::as_array);
        if mounts.is_some_and(|mounts| {
            mounts.iter().any(|mount| {
                mount.get("source").and_then(serde_json::Value::as_str) == working_dir.to_str()
                    && mount.get("target").and_then(serde_json::Value::as_str)
                        == working_dir.to_str()
                    && mount
                        .get("readOnly")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(true)
            })
        }) {
            node.policy.read_paths.push(working_dir.clone());
        }
    }
    #[cfg(test)]
    if let Some(observed) = &overrides.native_observed_paths {
        *observed.lock().unwrap() = nodes.values().next().unwrap().policy.read_paths.clone();
    }
    // Provisioning must share one lifecycle across all nodes in a workflow;
    // retaining any one of them keeps all native execution resources alive.
    let native_lifecycle = nodes.values().next().map(|node| node.lifecycle.clone());
    if let (Some(lifecycle), Some(state)) = (&native_lifecycle, native_state) {
        lifecycle.retain_resource(state);
    }
    debug_assert!(nodes.values().all(|node| {
        native_lifecycle
            .as_ref()
            .is_some_and(|lifecycle| Arc::ptr_eq(lifecycle, &node.lifecycle))
    }));
    let native = ServerNativeHost::from_host_config(nodes, inventory.clone(), ctx.env.clone());
    #[cfg(target_os = "linux")]
    let native = native
        .with_linux_brokers(overrides.linux_brokers.clone())
        .map_err(BuildError::Rejected)?;
    #[cfg(target_os = "macos")]
    let native = match apple_admission {
        Some(admission) => native.with_apple_admission(admission),
        None => native,
    };
    #[cfg(not(target_os = "macos"))]
    let _ = apple_admission;
    let native = Arc::new(native);
    let mut ports = default_builtin_ports(LocalHostConfig {
        root: app_root,
        home: ctx.home.clone(),
        executable: ctx.executable.clone(),
        store: config.store.store.clone(),
        clock: clock.clone(),
        stores: host::plugin_stores(ctx, &working_dir)?,
        admission: Arc::new(host::plugin_admission),
        grants: host::grants_with_inbound(
            ctx,
            &inventory,
            origin.clone(),
            id.clone(),
            &config.artifact_root,
            definition
                .authored()
                .nodes
                .iter()
                .chain(&definition.authored().node_registry)
                .any(|node| {
                    let plugin = match &node.kind {
                        NodeKind::Plugin(plugin) => Some(plugin),
                        NodeKind::Registry(registry) => registry.plugin.as_ref(),
                        _ => None,
                    };
                    plugin
                        .is_some_and(|plugin| plugin.plugin_id.as_str() == "noko/typesafe-decision")
                }),
            overrides.inbound.as_ref(),
        )
        .await?,
    });
    if let Some(serve) = &overrides.serve_plugins {
        ports.registry = serve.registry.clone();
        let launch = ports.launch.clone();
        let api_url = serve.api_url.clone();
        ports.launch = Arc::new(move || {
            let mut host = launch();
            host.api_url = api_url.clone();
            host
        });
    }
    let bindings_present = !bindings.is_empty();
    if bindings_present {
        ports.bindings = Arc::new(move || {
            bindings
                .iter()
                .map(
                    |(workflow, package, action)| noko_adapter::workflow_plugin::WorkflowBinding {
                        workflow: workflow.clone(),
                        package: package.clone(),
                        action: action.clone(),
                    },
                )
                .collect()
        });
    }
    if let Some(timeout) = overrides.sandbox_timeout {
        ports.timeout = ports.timeout.min(timeout);
    }
    type PluginPorts = (
        Option<Arc<dyn noko_session::PluginResolver>>,
        Option<Arc<dyn noko_session::PluginExecutor>>,
    );
    let (plugin_resolver, plugin_executor): PluginPorts = if bindings_present
        && overrides.serve_plugins.is_some()
    {
        let adapter = Arc::new(
            standalone_policy::serve_adapter(id.clone(), &ports).map_err(BuildError::Rejected)?,
        );
        (Some(adapter.clone()), Some(adapter))
    } else if bindings_present {
        let adapter =
            Arc::new(standalone_policy::adapter(id.clone(), &ports).map_err(BuildError::Rejected)?);
        (Some(adapter.clone()), Some(adapter))
    } else {
        (None, None)
    };
    let callee_resolver = Arc::new(CatalogCalleeResolver {
        catalog: catalog.clone(),
        owner: ExecutionPrincipal::local_host_owner(),
        plugin_catalog: PluginCatalog {
            allowed: allowed.clone(),
        },
        actions: actions.clone(),
        prepared: std::sync::Mutex::new(Default::default()),
    });
    let preparer = Arc::new(CalleePreparer {
        context: overlay_composition(ctx, &HostOverrides::default()),
        working_dir: working_dir.clone(),
        store: LocalSessionStore {
            store: config.store.store.clone(),
            locks: config.store.locks.clone(),
        },
        artifact_root: config.artifact_root.clone(),
        scenario: scenario_path,
        actions: actions.clone(),
        extra_plugins: extra_plugins.iter().map(|s| (*s).to_owned()).collect(),
        overrides: {
            let mut callee_overrides = overrides.clone();
            callee_overrides.inbound = None;
            callee_overrides
        },
        resolver: callee_resolver.clone(),
    });
    let monitored: Arc<dyn StepExecutionDriver> = Arc::new(WithExternalCallees {
        inner: host::monitored_routes_with_native(
            &source,
            definition.authored(),
            &bundle.node_payloads,
            clock.clone(),
            receipt.clone(),
        )
        .map_err(BuildError::Rejected)?,
        resolver: callee_resolver,
    });
    let inline = Arc::new(InlineCatalogFactory {
        catalog: catalog.clone(),
        selectors: [(name.clone(), (origin.clone(), id.clone()))].into(),
        plugins: PluginCatalog { allowed },
        actions,
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: monitored.clone(),
            monitored_factory: Some(Arc::new(move |w, p| {
                host::monitored_routes_with_native(
                    &source2,
                    w.definition.authored(),
                    p,
                    clock2.clone(),
                    receipt2.clone(),
                )
            })),
            output: Arc::new(UnroutedOutput),
            projector: Arc::new(UnroutedOutput),
            plugin_resolver,
            plugin_executor,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let (provider, factory) = catalog_provider(
        inline,
        native,
        ports,
        ProviderControls {
            local_routes: true,
            locks: Some(config.store.locks.clone()),
            direct_driver: Some(
                DirectDriverRegistration::new(identity.clone(), monitored.clone())
                    .map_err(|e| BuildError::Usage(e.into()))?,
            ),
        },
    )
    .map_err(BuildError::Rejected)?;
    let trusted = factory.resolve(&name, None).map_err(BuildError::Rejected)?;
    let context = noko_workflow::validate::ValidationContext {
        catalog: &trusted.catalog,
        actions: &trusted.actions,
    };
    let validation = noko_workflow::validate::DefaultValidator.validate_with_payloads(
        trusted.definition,
        &trusted.payloads,
        &context,
    );
    // Reject unsupported local publication before creating a session. Launch still
    // performs its own validation; this precheck does not replace that gate.
    if let Ok(validated) = validation {
        noko_runner::runner::local_routes::LocalRoutePublisher::new(
            Arc::new(validated),
            &trusted.payloads,
        )
        .map_err(|_| rejected("Local publication is not supported"))?;
    }
    Ok((
        LocalExecution {
            provider,
            factory,
            store: config.store,
            monitored,
            identity,
            temporary: None,
            callee_preparer: Some(preparer),
            native_lifecycle,
        },
        name,
        id,
    ))
}

#[cfg(test)]
#[path = "tests/mounts.rs"]
mod mount_tests;

/// Compose a synthetic catalog workflow around one standalone action.
#[allow(dead_code)]
pub(crate) async fn build_standalone(
    ctx: &Composition,
    config: LocalExecutionConfig,
    node_ref: &str,
    node_config: serde_json::Value,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    build_standalone_with_overrides(
        ctx,
        config,
        node_ref,
        node_config,
        &HostOverrides::default(),
    )
    .await
}

pub(crate) async fn build_standalone_with_overrides(
    ctx: &Composition,
    mut config: LocalExecutionConfig,
    node_ref: &str,
    node_config: serde_json::Value,
    overrides: &HostOverrides,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    let node_config = overrides.node_config.clone().unwrap_or(node_config);
    let temporary = tempfile::tempdir().map_err(|e| BuildError::Usage(e.to_string()))?;
    let mut actions = Vec::new();
    let node = {
        use noko_plugin::resolution::{PluginResolver, ResolvedWorkflowAction};
        let stores = host::plugin_stores(ctx, &config.working_dir)?;
        let refs: Vec<_> = stores.iter().map(Arc::as_ref).collect();
        let admission = host::plugin_admission().map_err(BuildError::Rejected)?;
        let selected = PluginResolver::new(&refs, &admission)
            .resolve(node_ref)
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        standalone_policy::check(&selected, overrides).map_err(BuildError::Usage)?;
        let mut canonical = selected.workflow_id().to_owned();
        if let ResolvedWorkflowAction::External(action) = selected {
            canonical = format!("{}/{}", action.plugin_id().as_str(), action.action_name());
            actions.push(noko_workflow::validate::ResolvedPluginAction {
                canonical_id: PluginId::new(action.workflow_id())
                    .map_err(|e| BuildError::Usage(e.to_string()))?,
                package_id: action.plugin_id().as_str().to_owned(),
                action_name: action.action_name().to_owned(),
                version: action.version(),
                integrity_digest: action.manifest_digest(),
                manifest_root: action.plugin_root().to_owned(),
                entrypoint: action.pinned_executable().to_owned(),
                enabled: true,
            });
        }
        serde_json::json!({"id": "standalone", "kind": "plugin", "pluginId": canonical, "config": node_config})
    };
    let node_id = node
        .get("id")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("standalone");
    let workflow = serde_json::json!({"id":"standalone", "nodes":[node.clone()], "steps":[{"id":node_id,"nodeId":node_id}]});
    std::fs::write(temporary.path().join("workflow.json"), workflow.to_string())
        .map_err(|e| BuildError::Usage(e.to_string()))?;
    config.workflow_ref = WorkflowRef::Path(temporary.path().to_owned());
    let (mut execution, name, id) =
        build_with_actions(ctx, config, actions, &[], overrides, None).await?;
    execution.temporary = Some(temporary);
    Ok((execution, name, id))
}

#[cfg(test)]
#[path = "build_work_tests.rs"]
mod work_tests;
