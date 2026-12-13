//! Construct local execution capabilities before creating a session.
pub(crate) mod db_stage;
pub(crate) mod external;
mod mod_inbound;
mod native_state;
mod plugin_candidates;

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
pub(crate) use native_state::create_native_state;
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
    agent_node::{default_backend, payload_node_type},
    model::{NodeKind, PluginId, WorkflowDefinition},
    validate::PluginCatalog,
};
#[allow(unused_imports)] // Preserve the existing crate-visible facade.
pub(crate) use plugin_candidates::{build_standalone, build_standalone_with_overrides};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::Arc,
};

pub(crate) struct LocalExecutionConfig {
    pub sandbox_policy: Option<noko_sandbox::SandboxPolicy>,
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
pub(super) fn registry_payload_is_agent(
    payload: Option<&serde_json::Value>,
    defaults: &noko_workflow::model::WorkflowDefaults,
) -> bool {
    payload.and_then(|payload| payload_node_type(payload, default_backend(defaults)))
        == Some("agent")
}
pub(crate) async fn build(
    ctx: &Composition,
    config: LocalExecutionConfig,
) -> Result<LocalExecution, BuildError> {
    build_with_identity(ctx, config)
        .await
        .map(|(execution, _, _)| execution)
}

/// Build a drone execution while retaining its host-provided sandbox policy.
/// Live drone launches remain fail-closed pending real-process verification.
pub(crate) async fn build_with_sandbox_policy(
    ctx: &Composition,
    config: LocalExecutionConfig,
    policy: noko_sandbox::SandboxPolicy,
    overrides: &HostOverrides,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    let mut config = config;
    config.sandbox_policy = Some(policy);
    build_with_overrides(ctx, config, overrides).await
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
    Composition { env, ..ctx.clone() }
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
    let sandbox_profile: Option<noko_ai_agents::driver::acp_external::SeatbeltProfile> =
        if config.scenario.is_none() {
            if let Some(policy) = &config.sandbox_policy {
                #[cfg(target_os = "macos")]
                {
                    let state = config.artifact_root.join("agent-sandbox");
                    noko_fsafe::ensure_private_dir(&state, &Default::default())
                        .map_err(|_| rejected("drone sandbox state unavailable"))?;
                    let state = state
                        .canonicalize()
                        .map_err(|_| rejected("drone sandbox state unavailable"))?;
                    let mut policy = policy.clone();
                    if !policy
                        .write_paths
                        .iter()
                        .any(|path| path == &policy.working_dir)
                    {
                        if state.starts_with(&working_dir) || working_dir.starts_with(&state) {
                            return Err(rejected("drone sandbox state overlaps workspace"));
                        }
                        policy.read_paths.push(working_dir.clone());
                        policy.working_dir = state.clone();
                    }
                    for tools in [
                        "/Applications/Xcode.app/Contents/Developer",
                        "/Library/Developer/CommandLineTools",
                    ] {
                        let path = std::path::Path::new(tools);
                        if path.is_dir() {
                            policy.read_paths.push(path.to_path_buf());
                        }
                    }
                    for launcher in [
                        ctx.parity_overrides.cursor(),
                        ctx.parity_overrides.kiro(),
                        ctx.parity_overrides.muse(),
                        ctx.parity_overrides.opencode(),
                    ]
                    .into_iter()
                    .flatten()
                    {
                        policy.read_paths.push(launcher.launcher.clone());
                    }
                    let host_paths = noko_sandbox::HostPaths {
                        app_root: app_root.clone(),
                        owner_home: ctx.home.clone(),
                        state_dir: state,
                    };
                    let render = move || {
                        let validated = noko_sandbox::validate_sandbox_policy(&policy, &host_paths)
                            .map_err(|_| {
                                noko_ai_agents::core::AgentError::InvalidParams(
                                    "drone sandbox policy rejected".into(),
                                )
                            })?;
                        // Validation adds isolated runtime state, home and temporary roots.
                        // Treat the workspace as read-only only when every admitted
                        // write stays within that separately checked state directory.
                        let read_only = policy.write_paths.is_empty()
                            && validated
                                .write_paths()
                                .iter()
                                .all(|path| path.starts_with(&host_paths.state_dir));
                        noko_sandbox::render_seatbelt_profile(&validated)
                            .map(|profile| (profile, read_only))
                            .map_err(|_| {
                                noko_ai_agents::core::AgentError::InvalidParams(
                                    "drone sandbox policy rejected".into(),
                                )
                            })
                    };
                    render().map_err(|_| rejected("drone sandbox policy rejected"))?;
                    Some(Arc::new(render) as noko_ai_agents::driver::acp_external::SeatbeltProfile)
                }
                #[cfg(not(target_os = "macos"))]
                {
                    let _ = policy;
                    return Err(rejected("drone sandbox enforcement is unavailable"));
                }
            } else {
                None
            }
        } else {
            None
        };
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let selected_catalog = selected.is_some();
    let WorkflowRef::Registered(workflow_id) = config.workflow_ref;
    let (resolved, staged_temp) = match selected {
        Some(selected) => (selected, None),
        None => {
            let (resolved, stage) =
                resolve::stage_db_catalog(ctx, &config.store, &workflow_id, config.scope, true)?;
            (resolved, Some(stage))
        }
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
    mod_inbound::check_inbound(overrides, &definition).map_err(BuildError::Rejected)?;
    plugin_candidates::collect_plugin_candidates(
        ctx,
        &working_dir,
        &definition,
        overrides,
        extra_plugins,
        &mut actions,
    )?;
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
    #[cfg(test)]
    let mut inventory = if let Some(runner) = &overrides.container_inventory_runner {
        match noko_sandbox::ContainerRegistryStore::open(&ctx.app_root) {
            Ok(store) => {
                container::inventory_with_runner(
                    ctx,
                    &store,
                    None,
                    tokio_util::sync::CancellationToken::new(),
                    runner.as_ref(),
                )
                .await
            }
            Err(_) => Default::default(),
        }
    } else {
        host::container_inventory(ctx).await
    };
    #[cfg(not(test))]
    let mut inventory = host::container_inventory(ctx).await;
    let registry =
        ContainerRegistry::load(&app_root).map_err(|e| BuildError::Usage(e.to_string()))?;
    let defaults = &definition.authored().defaults;
    container::include_explicit_apple(
        ctx,
        &definition,
        &registry,
        &mut inventory,
        &ctx.env,
        defaults,
    )?;
    // `container.build` nodes get their local image before anything is
    // provisioned. A mock scenario runs no container, so it builds nothing.
    let images = if config.scenario.is_none() {
        #[cfg(test)]
        let build_runner: &dyn noko_procrun::ProcessRunner = overrides
            .native_test_runner
            .as_deref()
            .unwrap_or(&noko_procrun::SystemProcessRunner);
        #[cfg(not(test))]
        let build_runner: &dyn noko_procrun::ProcessRunner = &noko_procrun::SystemProcessRunner;
        super::image_build::prepare(
            ctx,
            &id,
            defaults,
            &bundle.node_payloads,
            &bundle.configured_workflow_directory,
            &working_dir,
            &mut inventory,
            build_runner,
        )
        .await?
    } else {
        super::image_build::BuiltImages::unchanged(&bundle.node_payloads)
    };
    // Node-file payloads carry their sandbox declarations separately from the
    // authored registry node. Check those declarations before provisioning too.
    let payload_nodes: Vec<_> = images
        .payloads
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
            defaults,
        )?;
    }
    let default_container = ctx
        .default_container_overrides()
        .map_err(|e| rejected(e.to_string()))?;
    let mut container_use = container::precheck(
        &definition,
        &registry,
        &inventory,
        &default_container,
        &ctx.env,
        defaults,
    )?;
    if let Some(payload_definition) = &payload_definition {
        container_use.merge(container::precheck(
            payload_definition,
            &registry,
            &inventory,
            &default_container,
            &ctx.env,
            defaults,
        )?);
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
    container::pre_dispatch_storage(
        ctx,
        &container_use,
        &working_dir,
        apple_admission.as_deref(),
    )
    .await?;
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
        let nodes: BTreeSet<String> = definition.authored().nodes.iter().chain(&definition.authored().node_registry).filter(|n| matches!(n.kind, NodeKind::Agent(_)) || matches!(&n.kind, NodeKind::Registry(r) if r.plugin.is_none() && registry_payload_is_agent(bundle.node_payloads.get(&n.id), &definition.authored().defaults))).map(|n| n.id.as_str().to_owned()).collect();
        // One scenario also answers the callees' nodes, as in Riela.
        if selected_catalog || calls_another_workflow(&definition) {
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
        #[allow(unused_mut)]
        let mut agent_host = if let Some(profile) = &sandbox_profile {
            host::sandboxed_agent_route_host(
                ctx,
                working_dir.clone(),
                clock.clone(),
                resume,
                profile.clone(),
                overrides.acp_session_token_limit,
                overrides.handoff_registrar.clone(),
            )
        } else {
            host::agent_route_host(
                ctx,
                working_dir.clone(),
                clock.clone(),
                resume,
                overrides.acp_session_token_limit,
            )
        };
        if sandbox_profile.is_some() {
            Arc::get_mut(&mut agent_host)
                .expect("new agent host is unique")
                .tool_kind_grants = overrides.tool_kind_grants.clone();
        }
        #[cfg(test)]
        if let Some(executor) = &overrides.agent_test_executor {
            Arc::get_mut(&mut agent_host)
                .expect("new agent host is unique")
                .executor = executor.clone();
        }
        #[cfg(test)]
        let agents = match &overrides.agent_replacement {
            Some(backend) => AgentRouteSource::Replaced {
                host: agent_host,
                backend: backend.clone(),
            },
            None => AgentRouteSource::Agents(agent_host),
        };
        #[cfg(not(test))]
        let agents = AgentRouteSource::Agents(agent_host);
        (agents, "noko-cli/monitored/v1".into())
    };
    let git = super::git_grant::compose(
        ctx,
        &app_root,
        &working_dir,
        &id,
        &definition,
        overrides.git,
    )
    .await?;
    let source2 = source.clone();
    let clock2 = clock.clone();
    let receipt2 = receipt.clone();
    let allowed: BTreeSet<PluginId> = LOCAL_DATA_BUILTINS
        .iter()
        .chain(
            [
                "noko/audio-segments",
                "noko/video-frames",
                "noko/typesafe-decision",
                "noko/cursor-sdk-worker",
                "noko/kiro-sdk-worker",
                "noko/muse-sdk-worker",
                "noko/opencode-sdk-worker",
                "noko/pi-sdk-worker",
            ]
            .iter(),
        )
        .chain(extra_plugins.iter())
        .chain(git.plugins().iter())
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
    let mut nodes = if crate::composition::native_nodes::has_container_nodes(
        &definition,
        &bundle.node_payloads,
    ) {
        let state = create_native_state(&app_root).map_err(BuildError::Usage)?;
        let host_paths = noko_sandbox::HostPaths {
            app_root: app_root.clone(),
            owner_home: ctx.home.clone(),
            state_dir: state,
        };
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
            payloads: &images.payloads,
            inventory: &inventory,
            registry: &registry,
            default_container: &default_container,
            env: &ctx.env,
            host: &host_paths,
            pool,
            clock: clock.clone(),
            identity: "noko-cli",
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
            crate::composition::native_nodes::NativeNodeError::ContainerRuntime(message) => {
                rejected(message)
            }
        })?
    } else {
        BTreeMap::new()
    };
    // Mount the workspace only when this node explicitly requests it read-only.
    for (id, node) in &mut nodes {
        let mounts = bundle
            .node_payloads
            .get(&id.node)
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
            #[cfg(target_os = "macos")]
            if node
                .container
                .as_ref()
                .is_some_and(|target| target.runtime() == noko_sandbox::ContainerRuntime::Docker)
            {
                return Err(rejected(format!(
                    "command node {}: Docker on macOS shares no host paths; remove \
                     sandbox.container.mounts or select apple-container",
                    id.node
                )));
            }
            #[cfg(target_os = "linux")]
            if !overrides.linux_brokers.contains_key(&id.node) {
                return Err(rejected(format!(
                    "command node {}: container nodes without a host broker share no host \
                     paths; remove sandbox.container.mounts",
                    id.node
                )));
            }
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
    if let Some(lifecycle) = &native_lifecycle {
        lifecycle.enable_execution_state(app_root.join("native-state"));
    }
    debug_assert!(nodes.values().all(|node| {
        native_lifecycle
            .as_ref()
            .is_some_and(|lifecycle| Arc::ptr_eq(lifecycle, &node.lifecycle))
    }));
    let default_container_overrides = ctx
        .default_container_overrides()
        .map_err(|e| rejected(e.to_string()))?;
    let native = ServerNativeHost::from_qualified_host_config(
        nodes,
        inventory.clone(),
        default_container_overrides,
    )
    .with_built_images(images.tags);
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
        admission: {
            let config_path = ctx.config_location().path.clone();
            Arc::new(move || host::plugin_admission_at(&config_path))
        },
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
    if let Some(grants) = ports.grants.get_mut(&(origin.clone(), id.clone())) {
        git.apply(grants)?;
    }
    #[cfg(test)]
    if let Some(grant) = &overrides.media_test_grant {
        ports
            .grants
            .get_mut(&(origin.clone(), id.clone()))
            .unwrap()
            .media = Some(grant.clone());
    }
    if !overrides.media_artifacts.is_empty()
        && overrides.media_artifact_workflow.as_ref() == Some(&(origin.clone(), id.clone()))
    {
        let grant = ports
            .grants
            .get_mut(&(origin.clone(), id.clone()))
            .and_then(|grants| grants.media.as_mut())
            .ok_or_else(|| BuildError::Usage("media attachment authority is unavailable".into()))?;
        grant.artifacts = overrides.media_artifacts.clone();
    }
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
        let adapter = Arc::new(
            standalone_policy::adapter(ctx, &working_dir, id.clone(), &ports)
                .await
                .map_err(BuildError::Rejected)?,
        );
        (Some(adapter.clone()), Some(adapter))
    } else {
        (None, None)
    };
    let library_events = overrides.library_events.clone();
    let factory_events = library_events.clone();
    let (preparer, monitored) = external::wrap_external_callees(
        external::ExternalInputs {
            ctx,
            sandbox_policy: config.sandbox_policy.clone(),
            catalog: &catalog,
            allowed: &allowed,
            actions: &actions,
            working_dir: &working_dir,
            store: &config.store,
            artifact_root: &config.artifact_root,
            scenario_path,
            extra_plugins,
            overrides,
        },
        || {
            let mut driver = host::monitored_routes_with_native(
                &source,
                definition.authored(),
                &bundle.node_payloads,
                clock.clone(),
                receipt.clone(),
            )?;
            driver.observer = library_events.clone().map(|events| {
                Arc::new(events) as Arc<dyn noko_runner::dispatch::BackendEventObserver>
            });
            host::bind_fanout_workspace(&mut driver, &working_dir);
            Ok(driver)
        },
    )?;
    let fanout_root = working_dir.clone();
    let inline = Arc::new(InlineCatalogFactory {
        catalog: catalog.clone(),
        selectors: [(name.clone(), (origin.clone(), id.clone()))].into(),
        plugins: PluginCatalog { allowed },
        actions,
        max_loop_iterations: definition.effective_loop_limit(),
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: monitored.clone(),
            monitored_factory: Some(Arc::new(move |w, p| {
                let mut driver = host::monitored_routes_with_native(
                    &source2,
                    w.definition.authored(),
                    p,
                    clock2.clone(),
                    receipt2.clone(),
                )?;
                driver.observer = factory_events.clone().map(|events| {
                    Arc::new(events) as Arc<dyn noko_runner::dispatch::BackendEventObserver>
                });
                host::bind_fanout_workspace(&mut driver, &fanout_root);
                Ok(driver)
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
    #[cfg(test)]
    let validation = validation
        .ok()
        .filter(|_| !overrides.skip_publication_precheck)
        .ok_or(());
    if let Ok(validated) = validation {
        noko_runner::runner::local_routes::LocalRoutePublisher::new(
            Arc::new(validated),
            &trusted.payloads,
        )
        .map_err(|error| rejected(format!("Local publication is not supported: {error}")))?;
    }
    Ok((
        LocalExecution {
            provider,
            factory,
            store: config.store,
            monitored,
            identity,
            temporary: None,
            staged_catalog: staged_temp,
            callee_preparer: Some(preparer),
            native_lifecycle,
        },
        name,
        id,
    ))
}

fn calls_another_workflow(definition: &noko_workflow::model::WorkflowDefinition) -> bool {
    use noko_workflow::model::TransitionTarget;
    definition.transitions().iter().any(|transition| {
        matches!(
            transition.target,
            TransitionTarget::CrossWorkflow { .. }
                | TransitionTarget::Fanout {
                    external_workflow_id: Some(_),
                    ..
                }
        )
    })
}

#[cfg(test)]
#[path = "tests/mounts.rs"]
mod mount_tests;

#[cfg(test)]
#[path = "build_work_tests.rs"]
mod work_tests;
