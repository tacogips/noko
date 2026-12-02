//! Assembly of the host's production GraphQL providers.
use std::{collections::BTreeMap, num::NonZeroUsize, path::PathBuf, sync::Arc};

use noko_graphql::{
    GraphqlProviderBundle,
    definition::{DefinitionAuthority, DefinitionProvider},
    execution::ExecutionProvider,
    handover::{HandoverHost, HostTaskHandoverProvider},
    plugin::HostPluginProvider,
    registry::HostWorkflowRegistryProvider,
    routine::RoutineProvider,
};
use noko_plugin::{
    invocation::PluginInvocationRegistry, launcher::PluginLaunchHost, registry::PluginStore,
};
use noko_server::{
    configuration::{
        ConfigurationStore,
        provider::{ConfigurationDefaults, DurableConfigurationProvider},
    },
    console::ConsoleHost,
};

use super::{
    Composition,
    providers::{self, CatalogProviders},
    session_store::LocalSessionStore,
};

pub(crate) struct DefinitionPolicy;
impl noko_graphql::definition::host::DefinitionHostPolicy for DefinitionPolicy {
    fn authorize(
        &self,
        principal: &noko_graphql::definition::DefinitionPrincipal,
        _: &str,
    ) -> bool {
        let _ = principal;
        false
    }
    fn project(
        &self,
        _: &noko_graphql::definition::DefinitionPrincipal,
        _: &serde_json::Value,
    ) -> Option<serde_json::Value> {
        None
    }
    fn project_audit(
        &self,
        _: &noko_graphql::definition::DefinitionPrincipal,
        _: &str,
        _: &str,
    ) -> Option<(String, String)> {
        None
    }
}

/// Authorities and roots selected by the host, never by a GraphQL request.
pub(crate) struct BundleRoots {
    pub registry: noko_registry::service::RegistryService,
    pub retain_key: Vec<u8>,
    pub definitions: Arc<dyn DefinitionAuthority>,
    pub handover: Arc<dyn HandoverHost>,
    pub execution: Arc<dyn ExecutionProvider>,
    pub invocations: PluginInvocationRegistry,
    pub event_root: PathBuf,
    pub routine_root: String,
    pub configuration: ConfigurationDefaults,
    pub api_url: Option<url::Url>,
}

/// Host-approved inputs for the shared provider authorities.
pub(crate) struct HostAuthorityConfig {
    pub registry: noko_registry::service::RegistryService,
    pub definitions_root: Arc<noko_fsafe::Root>,
    pub definitions: BTreeMap<String, String>,
    pub definition_policy: Arc<dyn noko_graphql::definition::host::DefinitionHostPolicy>,
    pub handover_policies: Vec<noko_graphql::handover::HandoverPrincipalPolicy>,
    pub execution: Arc<dyn ExecutionProvider>,
    pub invocations: PluginInvocationRegistry,
    pub event_root: PathBuf,
    pub routine_root: String,
    pub configuration: ConfigurationDefaults,
    pub api_url: Option<url::Url>,
}

/// Construct host authorities only from explicitly approved roots and grants.
pub(crate) fn host_roots(
    ctx: &Composition,
    config: HostAuthorityConfig,
) -> Result<BundleRoots, String> {
    let retain_key = registry_retain_key(&ctx.app_root)?;
    let definitions = noko_graphql::definition::host::PinnedDefinitionAuthority::new(
        config.definitions_root,
        config.definitions,
        config.definition_policy,
        4 * 1024 * 1024,
    );
    let handover = noko_graphql::handover::RuntimeHandoverHost::new(
        config.handover_policies,
        NonZeroUsize::new(2).ok_or("invalid capacity")?,
        NonZeroUsize::new(1_000_000).ok_or("invalid evidence limit")?,
    )
    .map_err(|e| format!("{e:?}"))?;
    Ok(BundleRoots {
        registry: config.registry,
        retain_key,
        definitions: Arc::new(definitions),
        handover: Arc::new(handover),
        execution: config.execution,
        invocations: config.invocations,
        event_root: config.event_root,
        routine_root: config.routine_root,
        configuration: config.configuration,
        api_url: config.api_url,
    })
}

fn registry_retain_key(app_root: &std::path::Path) -> Result<Vec<u8>, String> {
    use ring::rand::{SecureRandom, SystemRandom};
    use std::io::{Read, Seek, Write};
    let root = noko_fsafe::Root::open(app_root, true, None).map_err(|e| e.to_string())?;
    let directory = noko_fsafe::OwnerCheck {
        want_dir: true,
        require_single_link: false,
        allowed_perm: Some(0o700),
    };
    noko_fsafe::check_owner_policy(
        &root.stat_at("").map_err(|e| e.to_string())?.info,
        &directory,
        noko_fsafe::current_euid(),
    )
    .map_err(|e| e.to_string())?;
    let (mut file, info) = root
        .open_lock_file("registry-retain.key", 0o600)
        .map_err(|e| e.to_string())?;
    let policy = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    noko_fsafe::check_owner_policy(&info, &policy, noko_fsafe::current_euid())
        .map_err(|e| e.to_string())?;
    file.lock().map_err(|e| e.to_string())?;
    let size = file.metadata().map_err(|e| e.to_string())?.len();
    if size == 0 {
        let mut key = [0u8; 32];
        SystemRandom::new()
            .fill(&mut key)
            .map_err(|_| "random generation failed")?;
        file.write_all(&key)
            .and_then(|()| file.sync_all())
            .map_err(|e| e.to_string())?;
        return Ok(key.to_vec());
    }
    if size != 32 {
        return Err("invalid registry retain key".into());
    }
    file.rewind().map_err(|e| e.to_string())?;
    let mut key = vec![0; 32];
    file.read_exact(&mut key).map_err(|e| e.to_string())?;
    Ok(key)
}

/// Build the domain providers from host-selected roots and authorities.
pub(crate) fn bundle(
    ctx: &Composition,
    store: &LocalSessionStore,
    roots: BundleRoots,
) -> Result<GraphqlProviderBundle, String> {
    bundle_with_routine_authority(
        ctx,
        store,
        roots,
        noko_server::builtin_execution::HostRoutineAuthority::AuthenticatedOwner,
    )
}

fn bundle_with_routine_authority(
    ctx: &Composition,
    store: &LocalSessionStore,
    roots: BundleRoots,
    authority: noko_server::builtin_execution::HostRoutineAuthority,
) -> Result<GraphqlProviderBundle, String> {
    let registry = HostWorkflowRegistryProvider::new(
        roots.registry,
        roots.retain_key,
        noko_redact::Redactor::new(),
    )
    .map_err(|e| format!("{e:?}"))?;
    let stores = [
        ctx.home.join(".noko/plugins"),
        ctx.cwd.join(".noko/plugins"),
    ]
    .iter()
    .filter(|path| crate::commands::plugin::store_exists(path))
    .map(|path| PluginStore::open(path))
    .collect::<Result<Vec<_>, _>>()
    .map_err(|e| e.to_string())?;
    let plugins = HostPluginProvider::new(
        stores,
        super::execution::host::plugin_admission().map_err(|e| e.message)?,
        roots.invocations,
        PluginLaunchHost {
            app_root: ctx.app_root.clone(),
            owner_home: ctx.home.clone(),
            worker_executable: ctx.executable.canonicalize().map_err(|e| e.to_string())?,
            api_url: roots.api_url,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        },
    );
    let config_store = ConfigurationStore::open(&ctx.app_root).map_err(|e| format!("{e:?}"))?;
    let configuration = DurableConfigurationProvider::new(config_store, roots.configuration)
        .map_err(|e| format!("{e:?}"))?;
    let handover = HostTaskHandoverProvider::new(
        ctx.app_root.clone(),
        store.store.clone(),
        roots.handover,
        Arc::new(noko_clock::SystemClock),
        NonZeroUsize::new(2).ok_or("invalid handover capacity")?,
    );
    let mutable = noko_registry::mutable::MutableRegistry::new(
        ctx.app_root.join("workflows/temporary-workflows"),
        ctx.app_root.join("tmp"),
    );
    let catalog = Arc::new(noko_registry::catalog::Catalog::new(
        roots.event_root.clone(),
        ctx.app_root.join("workflows"),
        mutable.clone(),
    ));
    let activator = noko_server::builtin_execution::host_routine_activator(
        Arc::new(
            noko_registry::service::RegistryService::with_shared_catalog(mutable, catalog.clone()),
        ),
        catalog,
        authority,
    );
    Ok(GraphqlProviderBundle {
        registry: Arc::new(registry),
        plugins: Arc::new(plugins),
        routines: Arc::new(RoutineProvider::new(
            store.store.clone(),
            roots.event_root,
            roots.routine_root,
            Some(activator),
            None,
        )),
        definition: Arc::new(DefinitionProvider::new(
            store.store.clone(),
            roots.definitions,
        )),
        handover: Arc::new(handover),
        execution: roots.execution,
        console: Arc::new(ConsoleHost::default()),
        configuration: Arc::new(configuration),
        providers: Arc::new(CatalogProviders {
            registry: noko_modelcatalog::FileProviderRegistry::open(&ctx.app_root)
                .map_err(|e| e.to_string())?,
            probe: providers::probe(&ctx.env),
            env: ctx.env.clone(),
        }),
    })
}

/// Assemble the in-process CLI schema with the supplied host authorities.
/// CLI-created routines belong to the local principal. Legacy ownerless rows
/// cannot deactivate workflows through HTTP; that authority fails closed.
pub(crate) fn cli_schema(
    ctx: &Composition,
    store: &LocalSessionStore,
    roots: BundleRoots,
) -> Result<noko_graphql::GraphqlSchema, String> {
    Ok(noko_graphql::GraphqlSchema::with_full_providers(
        noko_graphql::HostSurfaceProfile::CliLibrary,
        bundle_with_routine_authority(
            ctx,
            store,
            roots,
            noko_server::builtin_execution::HostRoutineAuthority::TrustedLocal,
        )?,
        false,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_graphql::{
        configuration::ModelCatalog,
        definition::DefinitionPrincipal,
        definition::host::{DefinitionHostPolicy, PinnedDefinitionAuthority},
        execution::{
            ExecutionFactory, ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow,
        },
        handover::RuntimeHandoverHost,
    };
    use noko_runner::dispatch::driver::DispatchDriver;
    use noko_workflow::validate::{NodePayloads, ValidatedWorkflow};

    struct Policy;
    impl DefinitionHostPolicy for Policy {
        fn authorize(&self, _: &DefinitionPrincipal, _: &str) -> bool {
            false
        }
        fn project(
            &self,
            _: &DefinitionPrincipal,
            _: &serde_json::Value,
        ) -> Option<serde_json::Value> {
            None
        }
        fn project_audit(
            &self,
            _: &DefinitionPrincipal,
            _: &str,
            _: &str,
        ) -> Option<(String, String)> {
            None
        }
    }
    struct Factory;
    impl ExecutionFactory for Factory {
        fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
            Err(rejected())
        }
        fn driver(
            &self,
            _: &ValidatedWorkflow,
            _: &NodePayloads,
        ) -> Result<DispatchDriver, ExecutionRejection> {
            Err(rejected())
        }
    }
    fn rejected() -> ExecutionRejection {
        ExecutionRejection {
            code: "TEST".into(),
            message: "fixture has no workflows".into(),
        }
    }

    #[test]
    fn graphql_bundle_registry_key_is_persistent() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let first = registry_retain_key(&root).unwrap();
        assert_eq!(first.len(), 32);
        assert_eq!(first, registry_retain_key(&root).unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(root.join("registry-retain.key"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
        }
    }

    #[tokio::test]
    async fn graphql_bundle_cli_library_builds_schema() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap();
        let app_root = path.join("app");
        noko_fsafe::ensure_private_dir(&app_root, &Default::default()).unwrap();
        let ctx = Composition {
            env: Default::default(),
            home: path.clone(),
            cwd: path.clone(),
            app_root: app_root.clone(),
            executable: std::env::current_exe().unwrap(),
        };
        let workflows = app_root.join("workflows/temporary-workflows");
        for path in [
            app_root.join("tmp"),
            app_root.join("workflows"),
            workflows.clone(),
            workflows.join(".registry-state"),
            workflows.join(".registry-state/locks"),
            workflows.join(".registry-state/transactions"),
            workflows.join("flow"),
            path.join("project"),
        ] {
            std::fs::create_dir_all(&path).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
            }
        }
        std::fs::write(
            workflows.join("flow/workflow.json"),
            br#"{"id":"flow","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let store = LocalSessionStore::open(None, &ctx).unwrap();
        let registry = noko_registry::mutable::MutableRegistry::new(
            app_root.join("workflows"),
            app_root.join("tmp"),
        );
        let root = Arc::new(noko_fsafe::Root::open(&app_root, true, None).unwrap());
        let definitions = Arc::new(PinnedDefinitionAuthority::new(
            root,
            BTreeMap::new(),
            Arc::new(Policy),
            1024,
        ));
        let handover = Arc::new(
            RuntimeHandoverHost::new(
                vec![],
                NonZeroUsize::new(1).unwrap(),
                NonZeroUsize::new(1024).unwrap(),
            )
            .unwrap(),
        );
        let execution = Arc::new(SqliteExecutionProvider::new(
            store.store.clone(),
            Arc::new(Factory),
            Arc::new(noko_clock::SystemClock),
        ));
        let defaults = ConfigurationDefaults {
            profile: "default".into(),
            assistance: "on".into(),
            vendor: "fixture".into(),
            model: "fixture".into(),
            model_catalogs: vec![ModelCatalog {
                vendor: "fixture".into(),
                models: vec!["fixture".into()],
            }],
            color_scheme: "light".into(),
            color_options: vec!["light".into()],
            http_enabled: false,
            http_port: 8787,
            bound_port: None,
        };
        let roots = BundleRoots {
            registry: noko_registry::service::RegistryService::new(registry),
            retain_key: vec![1; 32],
            definitions,
            handover,
            execution,
            invocations: PluginInvocationRegistry::new(),
            event_root: path.join("project"),
            routine_root: "fixture".into(),
            configuration: defaults,
            api_url: None,
        };
        let schema = cli_schema(&ctx, &store, roots).unwrap();
        assert!(schema.sdl().contains("type Query"));
        let execute = |query: String| {
            schema.execute_as_routine(
                0,
                async_graphql::Request::new(query),
                noko_graphql::Scope::Operate,
                noko_graphql::registry::RegistryPrincipal {
                    id: "local".into(),
                    locally_trusted: true,
                    authoring: false,
                },
                noko_graphql::plugin::PluginPrincipal::Host,
                noko_graphql::routine::RoutinePrincipal {
                    scope: noko_graphql::Scope::Operate,
                    machine: false,
                    authenticated: false,
                },
            )
        };
        let created = execute(r#"mutation { createRoutine(input: {name: "Local", task: "Task", every: "1h", workflowName: "flow", deactivateWorkflowOnCompletion: true}) { routine { routineId } } }"#.into()).await.unwrap();
        assert!(created.errors.is_empty(), "{:?}", created.errors);
        let created = created.data.into_json().unwrap();
        let id = created["createRoutine"]["routine"]["routineId"]
            .as_str()
            .unwrap();
        let completed = execute(format!("mutation {{ completeRoutine(input: {{routineId: \"{id}\"}}) {{ accepted diagnostics }} }}")).await.unwrap();
        assert!(completed.errors.is_empty(), "{:?}", completed.errors);
        let completed = completed.data.into_json().unwrap();
        assert_eq!(completed["completeRoutine"]["accepted"], true);
        assert!(
            completed["completeRoutine"]["diagnostics"]
                .to_string()
                .contains("deactivated")
        );
        let mutable = noko_registry::mutable::MutableRegistry::new(workflows, app_root.join("tmp"));
        let catalog = noko_registry::catalog::Catalog::new(
            path.join("project"),
            app_root.join("workflows"),
            mutable,
        );
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::User,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: true,
        };
        assert!(!catalog.resolve(&query).unwrap().candidate.active);
    }
}
