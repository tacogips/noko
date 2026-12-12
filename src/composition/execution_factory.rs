//! Shared production execution construction for the listener and trusted local CLI.
use crate::composition::{Composition, execution::host, session_store::LocalSessionStore};
use noko_plugin::invocation::PluginInvocationRegistry;
use noko_server::builtin_execution::{
    self as execution, AgentRouteSource, InlineCatalogFactory, InlineDispatchPorts,
    LocalHostConfig, SqliteBackendEventReceipt, UnroutedOutput,
};
use std::{collections::BTreeMap, path::Path, sync::Arc};

/// Long-lived entry point for request-specific local execution composition.
pub(crate) struct RequestExecutionFactory {
    pub registry: PluginInvocationRegistry,
    pub api_url: Option<url::Url>,
}

impl RequestExecutionFactory {
    pub(crate) async fn prepare(
        &self,
        ctx: &Composition,
        config: crate::composition::execution::build::LocalExecutionConfig,
        overrides: &crate::composition::execution::host_overrides::HostOverrides,
    ) -> Result<
        (
            crate::composition::execution::provider::LocalExecution,
            String,
            noko_workflow::model::WorkflowId,
        ),
        String,
    > {
        let mut overrides = overrides.clone();
        overrides.serve_plugins = Some(
            crate::composition::execution::host_overrides::ServePlugins {
                registry: self.registry.clone(),
                api_url: self.api_url.clone(),
            },
        );
        crate::composition::execution::build::build_with_overrides(ctx, config, &overrides)
            .await
            .map_err(|error| error.to_string())
    }
}

struct ServeCalleePreflight {
    context: Composition,
    catalog: Arc<noko_registry::catalog::Catalog>,
    allowed: std::collections::BTreeSet<noko_workflow::model::PluginId>,
    actions: Vec<noko_workflow::validate::ResolvedPluginAction>,
    working_dir: std::path::PathBuf,
    store: LocalSessionStore,
    registry: PluginInvocationRegistry,
}

impl noko_graphql::execution::ExternalCalleePreflight for ServeCalleePreflight {
    fn prepare<'a>(
        &'a self,
        principal: &'a noko_graphql::execution::ExecutionPrincipal,
        workflow: &'a noko_workflow::model::WorkflowDefinition,
        resume: bool,
    ) -> noko_graphql::execution::ExternalCalleePreflightFuture<'a> {
        Box::pin(async move {
            use crate::composition::execution::{
                build::external::{ExternalInputs, prepare_external_callees_for_principal},
                host_overrides::{HostOverrides, ServePlugins},
            };
            let overrides = HostOverrides {
                serve_plugins: Some(ServePlugins {
                    registry: self.registry.clone(),
                    api_url: None,
                }),
                ..HostOverrides::default()
            };
            let artifact_root = self.context.app_root.join("artifacts");
            let preparer = prepare_external_callees_for_principal(
                ExternalInputs {
                    ctx: &self.context,
                    sandbox_policy: None,
                    catalog: &self.catalog,
                    allowed: &self.allowed,
                    actions: &self.actions,
                    working_dir: &self.working_dir,
                    store: &self.store,
                    artifact_root: &artifact_root,
                    scenario_path: None,
                    extra_plugins: &[],
                    overrides: &overrides,
                },
                principal.clone(),
            );
            if resume {
                preparer.prepare_resume(workflow).await?;
            } else {
                preparer.prepare(workflow).await?;
            }
            Ok(Some(preparer.resolver.clone()
                as Arc<
                    dyn noko_runner::runner::fanout::external::ExternalCalleeResolver,
                >))
        })
    }
}

pub(crate) struct ExecutionAssembly {
    pub clock: Arc<dyn noko_clock::Clock>,
    pub provider: Arc<noko_graphql::execution::SqliteExecutionProvider>,
}

pub(crate) async fn build(
    ctx: &Composition,
    working_dir: &Path,
    store: &LocalSessionStore,
    registry: &PluginInvocationRegistry,
) -> Result<ExecutionAssembly, String> {
    build_with_cancel(
        ctx,
        working_dir,
        store,
        registry,
        tokio_util::sync::CancellationToken::new(),
    )
    .await
}

pub(crate) async fn build_with_cancel(
    ctx: &Composition,
    working_dir: &Path,
    store: &LocalSessionStore,
    registry: &PluginInvocationRegistry,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<ExecutionAssembly, String> {
    #[cfg(not(target_os = "macos"))]
    let _ = &cancel;
    let working_dir = working_dir.to_path_buf();
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let mut inventory = host::container_inventory(ctx).await;
    let mutable = noko_registry::mutable::MutableRegistry::new(
        ctx.app_root.join("workflows/temporary-workflows"),
        ctx.app_root.join("tmp"),
    );
    let catalog = Arc::new(super::parents::with_installed_parents(
        noko_registry::catalog::Catalog::new(
            working_dir.clone(),
            ctx.app_root.join("workflows"),
            mutable.clone(),
        ),
        &ctx.app_root,
        &working_dir,
    ));
    let mut selectors = BTreeMap::new();
    for entry in catalog.list().map_err(|e| e.to_string())? {
        let name = entry.candidate.workflow_name;
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::Auto,
            name: name.clone(),
            origin_id: None,
            include_deactivated: false,
        };
        match catalog.resolve(&query) {
            Ok(selected) => match noko_workflow::model::WorkflowId::new(&selected.workflow_id) {
                Ok(id) => {
                    selectors.insert(name, (selected.candidate.origin_id, id));
                }
                Err(error) => eprintln!("omitting workflow {name}: invalid workflow id: {error}"),
            },
            Err(error) => eprintln!("omitting workflow {name}: failed to resolve: {error}"),
        }
    }
    let mut workflows = Vec::new();
    for (name, (origin, _)) in &selectors {
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::Auto,
            name: name.clone(),
            origin_id: Some(origin.clone()),
            include_deactivated: false,
        };
        match catalog.load_resolved(&query) {
            Ok((_, bundle)) => {
                match noko_workflow::model::WorkflowDefinition::materialize(bundle.workflow) {
                    Ok(definition) => {
                        workflows.push((name.clone(), definition, bundle.node_payloads))
                    }
                    Err(error) => eprintln!(
                        "omitting workflow {name} from monitored routes: failed to materialize: {error}"
                    ),
                }
            }
            Err(error) => {
                eprintln!("omitting workflow {name} from monitored routes: failed to load: {error}")
            }
        }
    }
    let container_registry =
        noko_sandbox::ContainerRegistry::load(&ctx.app_root).map_err(|e| e.to_string())?;
    for (name, definition, payloads) in &workflows {
        if let Err(error) = crate::composition::execution::container::include_explicit_apple(
            ctx,
            definition,
            &container_registry,
            &mut inventory,
            &ctx.env,
            &definition.authored().defaults,
        ) {
            eprintln!("workflow {name}: {error}");
        }
        let nodes: Vec<_> = payloads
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
        if !nodes.is_empty() {
            let authored = serde_json::from_value(serde_json::json!({
                "id": "native-payload-check", "nodes": nodes,
            }))
            .map_err(|_| "invalid native node configuration".to_owned())?;
            let payload_definition =
                noko_workflow::model::WorkflowDefinition::materialize(authored)
                    .map_err(|_| "invalid native node configuration".to_owned())?;
            if let Err(error) = crate::composition::execution::container::include_explicit_apple(
                ctx,
                &payload_definition,
                &container_registry,
                &mut inventory,
                &ctx.env,
                &definition.authored().defaults,
            ) {
                eprintln!("workflow {name}: {error}");
            }
        }
    }
    let source = AgentRouteSource::Agents(host::agent_route_host(
        ctx,
        working_dir.clone(),
        clock.clone(),
        None,
        None,
    ));
    let receipt = Arc::new(SqliteBackendEventReceipt::new(store.store.clone()));
    let union: Vec<_> = workflows
        .iter()
        .map(|(_, definition, payloads)| (definition.authored(), payloads))
        .collect();
    let mut monitored =
        execution::monitored_routes_union(&source, &union, clock.clone(), receipt.clone())
            .or_else(|error| {
                eprintln!("workflow monitored routes unavailable: {}", error.message);
                execution::monitored_routes_union(&source, &[], clock.clone(), receipt.clone())
            })
            .map_err(|e| e.message)?;
    host::bind_fanout_workspace(&mut monitored, &working_dir);
    let monitored = Arc::new(monitored);
    let dynamic_source = source.clone();
    let dynamic_clock = clock.clone();
    let dynamic_receipt = receipt.clone();
    let dynamic_workspace = working_dir.clone();
    let allowed: std::collections::BTreeSet<noko_workflow::model::PluginId> =
        execution::LOCAL_DATA_BUILTINS
            .iter()
            .chain(
                [
                    "noko/typesafe-decision",
                    "noko/cursor-sdk-worker",
                    "noko/kiro-sdk-worker",
                    "noko/opencode-sdk-worker",
                    "noko/pi-sdk-worker",
                ]
                .iter(),
            )
            .map(|id| noko_workflow::model::PluginId::new(*id).map_err(|e| e.to_string()))
            .collect::<Result<_, _>>()?;
    let (provider_native_nodes, admitted_names) =
        native_nodes(ctx, &catalog, &selectors, &inventory, clock.clone())?;
    selectors.retain(|name, _| admitted_names.contains(name));
    let mut grants = BTreeMap::new();
    for (name, (origin, id)) in &selectors {
        let needs_decisions = workflows.iter().any(|(workflow_name, definition, _)| {
            workflow_name == name
                && definition
                    .authored()
                    .nodes
                    .iter()
                    .chain(&definition.authored().node_registry)
                    .any(|node| {
                        use noko_workflow::model::NodeKind;
                        let plugin = match &node.kind {
                            NodeKind::Plugin(plugin) => Some(plugin),
                            NodeKind::Registry(registry) => registry.plugin.as_ref(),
                            _ => None,
                        };
                        plugin.is_some_and(|plugin| {
                            plugin.plugin_id.as_str() == "noko/typesafe-decision"
                        })
                    })
        });
        grants.extend(
            host::grants(
                ctx,
                &inventory,
                origin.clone(),
                id.clone(),
                &ctx.app_root,
                needs_decisions,
            )
            .await
            .map_err(|e| e.to_string())?,
        );
    }
    let actions = Vec::new();
    let factory = Arc::new(InlineCatalogFactory {
        catalog: catalog.clone(),
        selectors,
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: allowed.clone(),
        },
        actions: actions.clone(),
        // Zero selects each workflow definition's effective limit in InlineCatalogFactory.
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: monitored.clone(),
            monitored_factory: Some(Arc::new(move |w, p| {
                let mut driver = execution::monitored_routes(
                    &dynamic_source,
                    w.definition.authored(),
                    p,
                    dynamic_clock.clone(),
                    dynamic_receipt.clone(),
                )?;
                host::bind_fanout_workspace(&mut driver, &dynamic_workspace);
                Ok(driver)
            })),
            output: Arc::new(UnroutedOutput),
            projector: Arc::new(UnroutedOutput),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let default_container_overrides = ctx
        .default_container_overrides()
        .map_err(|e| e.to_string())?;
    let native = execution::ServerNativeHost::from_qualified_host_config(
        provider_native_nodes,
        inventory.clone(),
        default_container_overrides,
    );
    #[cfg(target_os = "macos")]
    let native = match crate::composition::apple::admission(
        ctx,
        &noko_procrun::SystemProcessRunner,
        cancel.child_token(),
    )
    .await
    {
        Ok(Some(admission)) => native.with_apple_admission(admission),
        Ok(None) => native,
        Err(error) => {
            eprintln!("Apple container admission unavailable: {error}");
            native
        }
    };
    let native = Arc::new(native);
    let composed = execution::catalog_execution_factory_with_instances(
        factory,
        native,
        make_ports(ctx, &working_dir, store, registry, clock.clone(), grants)?,
        Some(Arc::new(
            crate::composition::instances::execution::InstanceProvider {
                home: ctx.home.clone(),
                cwd: ctx.cwd.clone(),
            },
        )),
    )
    .map_err(|e| e.message)?;
    let registration = noko_graphql::execution::DirectDriverRegistration::new(
        "noko-serve/monitored/v1".into(),
        monitored,
    )
    .map_err(str::to_owned)?;
    let preflight = ServeCalleePreflight {
        context: ctx.clone(),
        catalog,
        allowed,
        actions,
        working_dir,
        store: LocalSessionStore {
            store: store.store.clone(),
            locks: store.locks.clone(),
            database_path: store.database_path.clone(),
        },
        registry: registry.clone(),
    };
    let provider = Arc::new(
        noko_graphql::execution::SqliteExecutionProvider::new(
            store.store.clone(),
            composed,
            clock.clone(),
        )
        .with_local_routes()
        .with_execution_locks(store.locks.clone())
        .with_direct_driver(registration)
        .with_external_callee_preflight(Arc::new(preflight)),
    );
    Ok(ExecutionAssembly { clock, provider })
}

fn make_ports(
    ctx: &Composition,
    working_dir: &Path,
    store: &LocalSessionStore,
    registry: &PluginInvocationRegistry,
    clock: Arc<dyn noko_clock::Clock>,
    grants: BTreeMap<(String, noko_workflow::model::WorkflowId), execution::WorkflowGrants>,
) -> Result<execution::BuiltinPorts<execution::NoHostFetch, execution::NoHostBrowser>, String> {
    let mut ports = execution::default_builtin_ports(LocalHostConfig {
        root: ctx.app_root.clone(),
        home: ctx.home.clone(),
        executable: ctx.executable.clone(),
        store: store.store.clone(),
        clock,
        stores: host::plugin_stores(ctx, working_dir).map_err(|e| e.to_string())?,
        admission: {
            let home = ctx.home.clone();
            Arc::new(move || host::plugin_admission(&home))
        },
        grants,
    });
    ports.registry = registry.clone();
    Ok(ports)
}

fn native_nodes(
    ctx: &Composition,
    catalog: &noko_registry::catalog::Catalog,
    selectors: &BTreeMap<String, (String, noko_workflow::model::WorkflowId)>,
    inventory: &noko_sandbox::ContainerInventory,
    clock: Arc<dyn noko_clock::Clock>,
) -> Result<
    (
        BTreeMap<execution::NativeNodeKey, noko_adapter::NativeHostConfig>,
        std::collections::BTreeSet<String>,
    ),
    String,
> {
    use crate::composition::native_nodes::{self, NativeNodeInputs};
    use std::time::Duration;
    let registry =
        noko_sandbox::ContainerRegistry::load(&ctx.app_root).map_err(|e| e.to_string())?;
    let mut workflows = Vec::new();
    for (name, (origin, _)) in selectors {
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::Auto,
            name: name.clone(),
            origin_id: Some(origin.clone()),
            include_deactivated: false,
        };
        let (_, bundle) = match catalog.load_resolved(&query) {
            Ok(bundle) => bundle,
            Err(error) => {
                eprintln!("omitting workflow {name}: failed to load: {error}");
                continue;
            }
        };
        let definition =
            match noko_workflow::model::WorkflowDefinition::materialize(bundle.workflow) {
                Ok(definition) => definition,
                Err(error) => {
                    eprintln!("omitting workflow {name}: failed to materialize: {error}");
                    continue;
                }
            };
        workflows.push((name.clone(), definition, bundle.node_payloads));
    }
    if !workflows
        .iter()
        .any(|(_, definition, payloads)| native_nodes::has_container_nodes(definition, payloads))
    {
        return Ok((
            BTreeMap::new(),
            workflows.into_iter().map(|(name, _, _)| name).collect(),
        ));
    }
    let app_root = ctx.app_root.canonicalize().map_err(|e| e.to_string())?;
    let state = crate::composition::execution::build::create_native_state(&app_root)?;
    let host = noko_sandbox::HostPaths {
        state_dir: state,
        app_root: app_root.clone(),
        owner_home: ctx.home.clone(),
    };
    let pool = Arc::new(
        noko_sandbox::AdmissionPool::new(
            &app_root.join("admission-pool"),
            2,
            Duration::from_secs(1),
            Duration::ZERO,
        )
        .map_err(|e| e.to_string())?,
    );
    let default_container = ctx
        .default_container_overrides()
        .map_err(|e| e.to_string())?;
    let mut admitted = Vec::new();
    let mut names = std::collections::BTreeSet::new();
    for (name, definition, payloads) in &workflows {
        let make_input = || NativeNodeInputs {
            definition,
            payloads,
            inventory,
            registry: &registry,
            default_container: &default_container,
            env: &ctx.env,
            host: &host,
            pool: pool.clone(),
            clock: clock.clone(),
            identity: "noko-serve",
        };
        match native_nodes::provision(make_input()) {
            Ok(_) => {
                admitted.push(make_input());
                names.insert(name.clone());
            }
            Err(error) => {
                eprintln!("omitting workflow {name}: native node provisioning failed: {error}")
            }
        }
    }
    let nodes = native_nodes::provision_catalog(admitted).map_err(|e| e.to_string())?;
    if let Some(node) = nodes.values().next() {
        node.lifecycle
            .enable_execution_state(app_root.join("native-state"));
    }
    Ok((nodes, names))
}

#[cfg(test)]
#[path = "execution_factory_loopback_tests.rs"]
mod loopback_tests;

#[cfg(test)]
#[path = "execution_factory_fanout_tests.rs"]
mod fanout_tests;

#[cfg(test)]
#[path = "execution_factory_instance_tests.rs"]
mod instance_tests;

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use noko_registry::catalog::{
        Catalog, CatalogScope, DirectSource, WorkflowQuery, WorkflowScope,
    };
    use noko_registry::mutable::MutableRegistry;
    use noko_sandbox::{ContainerInventory, ContainerRuntime};
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn serve_native_state_is_not_allocated_by_provisioning() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let app = root.join("app");
        let home = root.join("home");
        let workflow = root.join("workflow");
        for dir in [&app, &home, &workflow] {
            std::fs::create_dir(dir).unwrap();
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::write(workflow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}"#).unwrap();
        std::fs::write(workflow.join("node.json"), r#"{"nodeType":"container","container":{"runtime":"default","command":["/bin/echo","hello"]}}"#).unwrap();
        let ctx = Composition::from_parts(
            Default::default(),
            [
                (
                    "NOKO_DEFAULT_CONTAINER_RUNTIME".into(),
                    "apple-container".into(),
                ),
                (
                    "NOKO_DEFAULT_CONTAINER_IMAGE".into(),
                    "fixture:latest".into(),
                ),
            ]
            .into(),
            home,
            root.clone(),
            app.clone(),
            root.join("noko"),
        );
        let catalog = Catalog::new(
            root.clone(),
            app.join("workflows"),
            MutableRegistry::new(app.join("workflows/temporary-workflows"), app.join("tmp")),
        )
        .with_direct_sources(vec![DirectSource {
            scope: CatalogScope::User,
            name: "fixture".into(),
            directory: workflow,
        }]);
        let selected = catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::Auto,
                name: "fixture".into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap();
        let selectors = [(
            "fixture".into(),
            (
                selected.candidate.origin_id,
                noko_workflow::model::WorkflowId::new("fixture").unwrap(),
            ),
        )]
        .into();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                "/usr/bin/docker".into(),
                ["fixture:latest".into()],
            )
            .unwrap();
        let (nodes, names) = native_nodes(
            &ctx,
            &catalog,
            &selectors,
            &inventory,
            Arc::new(noko_clock::SystemClock),
        )
        .unwrap();
        assert!(names.contains("fixture"));
        assert_eq!(nodes.len(), 1);
        let state_root = app.join("native-state");
        let entries: Vec<_> = std::fs::read_dir(&state_root)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert!(entries.is_empty());
        drop(nodes);
        assert_eq!(std::fs::read_dir(state_root).unwrap().count(), 0);
    }
}
