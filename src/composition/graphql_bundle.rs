//! Assembly of the host's production GraphQL providers.
#[path = "graphql_views.rs"]
pub(crate) mod views;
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

struct DbRoutineActivator {
    store: Arc<noko_store_sqlite::SqliteStore>,
    cwd: PathBuf,
    authority: noko_server::builtin_execution::HostRoutineAuthority,
}

impl DbRoutineActivator {
    fn check_owner(&self, principal: &str, owner: Option<&str>) -> Result<(), String> {
        match self.authority {
            noko_server::builtin_execution::HostRoutineAuthority::TrustedLocal => Ok(()),
            noko_server::builtin_execution::HostRoutineAuthority::AuthenticatedOwner => {
                if owner.is_some_and(|o| o != principal) {
                    return Err("routine deactivation requires owner authority".into());
                }
                Ok(())
            }
            noko_server::builtin_execution::HostRoutineAuthority::Deny => {
                Err("routine deactivation is denied".into())
            }
        }
    }

    fn require_user_workflow(&self, workflow: &str) -> Result<(), String> {
        let vis = super::execution::resolve::caller_visibility_for(&self.cwd, None);
        let record =
            noko_store_sqlite::workflows::lookup_visible_workflow(&self.store, workflow, &vis)
                .map_err(|e| e.to_string())?
                .ok_or_else(|| format!("unknown workflow '{workflow}'"))?;
        if record.source_kind != noko_store_sqlite::workflows::WorkflowSourceKind::User
            || !record.active
        {
            return Err("workflow is not an active user workflow".into());
        }
        Ok(())
    }
}

impl noko_registry::routine::Activator for DbRoutineActivator {
    fn deactivate(&self, workflow: &str) -> Result<(), String> {
        self.require_user_workflow(workflow)?;
        let vis = super::execution::resolve::caller_visibility_for(&self.cwd, None);
        noko_store_sqlite::workflows::set_workflow_active(&self.store, workflow, false, &vis)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn validate_deactivation_target(&self, workflow: &str) -> Result<(), String> {
        self.require_user_workflow(workflow)
    }

    fn authorize_owned_deactivation(
        &self,
        workflow: &str,
        principal: &str,
        owner: Option<&str>,
    ) -> Result<(), String> {
        self.check_owner(principal, owner)?;
        self.require_user_workflow(workflow)
    }

    fn deactivate_owned(
        &self,
        workflow: &str,
        principal: &str,
        owner: Option<&str>,
    ) -> Result<(), String> {
        self.check_owner(principal, owner)?;
        self.deactivate(workflow)
    }
}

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
    let plugins = plugin_provider(ctx, roots.invocations, roots.api_url)?;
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
    let activator: Arc<dyn noko_registry::routine::Activator + Send + Sync> =
        Arc::new(DbRoutineActivator {
            store: store.store.clone(),
            cwd: ctx.cwd.clone(),
            authority,
        });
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

pub(crate) fn plugin_provider(
    ctx: &Composition,
    invocations: PluginInvocationRegistry,
    api_url: Option<url::Url>,
) -> Result<HostPluginProvider, String> {
    let stores = [
        ctx.home.join(".noko/plugins"),
        ctx.cwd.join(".noko/plugins"),
    ]
    .iter()
    .filter(|path| crate::commands::plugin::store_exists(path))
    .map(|path| PluginStore::open(path))
    .collect::<Result<Vec<_>, _>>()
    .map_err(|e| e.to_string())?;
    Ok(HostPluginProvider::new(
        stores,
        super::execution::host::plugin_admission_for(ctx).map_err(|e| e.message)?,
        invocations,
        PluginLaunchHost {
            app_root: ctx.app_root.clone(),
            owner_home: ctx.home.clone(),
            worker_executable: ctx.executable.canonicalize().map_err(|e| e.to_string())?,
            api_url,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        },
    ))
}

/// Assemble the in-process CLI schema with the supplied host authorities.
/// CLI-created routines belong to the local principal. Legacy ownerless rows
/// cannot deactivate workflows through HTTP; that authority fails closed.
pub(crate) fn cli_schema(
    ctx: &Composition,
    store: &LocalSessionStore,
    roots: BundleRoots,
) -> Result<noko_graphql::GraphqlSchema, String> {
    let views = views::views(ctx, store, "default");
    Ok(noko_graphql::GraphqlSchema::with_full_providers(
        noko_graphql::HostSurfaceProfile::CliLibrary,
        bundle_with_routine_authority(
            ctx,
            store,
            roots,
            noko_server::builtin_execution::HostRoutineAuthority::TrustedLocal,
        )?,
        false,
    )
    .with_view_sources(noko_graphql::ViewSources {
        loop_views: views.loops,
        session_list: views.sessions,
        session_views: views.session,
        instance_views: views.instances,
    }))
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
        let ctx = Composition::from_parts(
            Default::default(),
            Default::default(),
            path.clone(),
            path.clone(),
            app_root.clone(),
            std::env::current_exe().unwrap(),
        );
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
        let store = LocalSessionStore::open(&ctx).unwrap();
        {
            let catalog = noko_workflow::validate::PluginCatalog::default();
            let vctx = noko_workflow::validate::ValidationContext {
                catalog: &catalog,
                actions: &[],
            };
            let admitted = noko_store_sqlite::workflows::admit_workflow(
                r#"{"id":"flow","nodes":[{"id":"run","kind":"agent"}],"steps":[{"id":"run","nodeId":"run"}]}"#,
                "{}",
                &[],
                &vctx,
            )
            .unwrap();
            noko_store_sqlite::workflows::register_user_workflow(&store.store, &admitted, true)
                .unwrap();
        }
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
        let record = noko_store_sqlite::workflows::lookup_visible_workflow(
            &store.store,
            "flow",
            &noko_store_sqlite::workflows::CallerVisibility::default(),
        )
        .unwrap()
        .unwrap();
        assert!(!record.active);
    }
}

/// Host adapter keeps control execution inside the serve composition.
pub(crate) struct InstanceControlAdapter {
    pub state: Arc<super::serve::ServeState>,
}

#[async_graphql::async_trait::async_trait]
impl noko_graphql::operator::InstanceControlHost for InstanceControlAdapter {
    async fn control(
        &self,
        _owner: &str,
        operation: &str,
        input: serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        super::instances::profile::scope(
            self.state.profile_root.clone(),
            super::instances::handle_control(operation, &input, &self.state, &self.state.cancel),
        )
        .await
    }
}

#[cfg(test)]
mod instance_control_security_tests {
    use super::*;
    use noko_graphql::operator::InstanceControlHost;

    #[tokio::test]
    async fn delegates_control_to_the_selected_profile() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let profile_root = root.join("team");
        let other_root = root.join("other");
        let definition = noko_workflow::instance::configuration::Definition {
            identity: "demo".into(),
            workflow_id: "flow".into(),
            source_identity: None,
            display_name: None,
            configuration: Default::default(),
        };
        super::super::instances::profile::scope(Some(profile_root.clone()), async {
            super::super::instances::store::modify(
                dir.path(),
                dir.path(),
                "demo",
                "user",
                None,
                |_| Ok(Some(definition)),
            )
            .unwrap();
        })
        .await;
        let sessions = root.join("sessions");
        noko_fsafe::ensure_private_dir(&sessions, &Default::default()).unwrap();
        let host = InstanceControlAdapter {
            state: Arc::new(super::super::serve::ServeState {
                monitor_store: Arc::new(noko_store_sqlite::SqliteStore::from_database(
                    noko_store_sqlite::schema::open(&sessions).unwrap(),
                )),
                monitor_notifier: None,
                app_root: dir.path().to_path_buf(),
                project_root: dir.path().to_path_buf(),
                execution: Arc::new(super::super::execution_factory::RequestExecutionFactory {
                    registry: PluginInvocationRegistry::new(),
                    api_url: None,
                }),
                cancel: tokio_util::sync::CancellationToken::new(),
                profile_root: Some(profile_root),
            }),
        };
        assert_eq!(
            host.control(
                "operator-a",
                "instance.executions",
                serde_json::json!({"identity": "demo"})
            )
            .await,
            Ok(serde_json::json!([])),
        );
        let other_host = InstanceControlAdapter {
            state: Arc::new(super::super::serve::ServeState {
                monitor_store: host.state.monitor_store.clone(),
                monitor_notifier: None,
                app_root: dir.path().to_path_buf(),
                project_root: dir.path().to_path_buf(),
                execution: host.state.execution.clone(),
                cancel: host.state.cancel.clone(),
                profile_root: Some(other_root),
            }),
        };
        assert_eq!(
            other_host
                .control(
                    "operator-b",
                    "instance.executions",
                    serde_json::json!({"identity": "demo"})
                )
                .await,
            Err("instance not found".to_owned()),
        );
    }
}
