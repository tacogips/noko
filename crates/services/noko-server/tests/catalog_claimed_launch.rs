#![forbid(unsafe_code)]

use noko_adapter::agent_routes::AgentRouteHost;
use noko_ai_agents::executor::ScriptedExecutor;
use noko_clock::SystemClock;
use noko_graphql::{
    Scope,
    execution::{
        DirectDriverRegistration, ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider,
        SessionExecutionLockRegistry,
    },
};
use noko_plugin::{lifecycle::PluginAdmission, manifest::Platform};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::dispatch::{
    AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
};
use noko_server::builtin_execution::{
    AgentRouteSource, InlineCatalogFactory, InlineDispatchPorts, LocalHostConfig, ProviderControls,
    ServerNativeHost, SqliteBackendEventReceipt, UnroutedOutput, catalog_provider,
    default_builtin_ports, monitored_routes,
};
use noko_session::{AdapterFuture, NodeOutcome, NodePayload, SessionId, SessionStore, StoreError};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{AuthoredWorkflow, NodeId, WorkflowId},
    validate::{NodePayloads, PluginCatalog},
};
use serde_json::{Value, json};
use std::time::Duration;
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

struct Scenario(AtomicUsize);
impl MonitoredNodeAdapter for Scenario {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        let value = self.0.fetch_add(1, Ordering::SeqCst) + 1;
        Box::pin(async move {
            Ok(NodeOutcome {
                output: json!({"value":value}),
            })
        })
    }
}
fn workflow() -> Value {
    serde_json::from_str(include_str!(
        "../../../../tests/fixtures/run/simple/workflow.json"
    ))
    .unwrap()
}
struct Fixture {
    _temp: tempfile::TempDir,
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    catalog: Arc<Catalog>,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for path in [
            &root,
            &root.join("temporary-workflows/.registry-state"),
            &root.join("temporary-workflows/.registry-state/locks"),
            &root.join("temporary-workflows/.registry-state/transactions"),
            &root.join("project"),
            &root.join("temporary"),
        ] {
            std::fs::create_dir_all(path).unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::create_dir_all(root.join("workflows/simple")).unwrap();
        std::fs::write(
            root.join("workflows/simple/workflow.json"),
            serde_json::to_vec(&workflow()).unwrap(),
        )
        .unwrap();
        let catalog = Arc::new(Catalog::new(
            root.join("project"),
            root.clone(),
            MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
        ));
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        Self {
            _temp: temp,
            root,
            store,
            catalog,
        }
    }
    fn count(&self, table: &str, session: Option<&str>) -> i64 {
        self.store
            .transaction(|tx| {
                let sql = if session.is_some() {
                    format!("SELECT count(*) FROM {table} WHERE session_id = ?1")
                } else {
                    format!("SELECT count(*) FROM {table}")
                };
                let mut stmt = tx
                    .connection()
                    .prepare(&sql)
                    .map_err(|e| StoreError::Backend(e.to_string()))?;
                match session {
                    Some(id) => stmt.query_row(params![id], |r| r.get(0)),
                    None => stmt.query_row([], |r| r.get(0)),
                }
                .map_err(|e| StoreError::Backend(e.to_string()))
            })
            .unwrap()
    }
    async fn launch(&self, locked: bool) -> String {
        let clock = Arc::new(SystemClock);
        let source: AuthoredWorkflow = serde_json::from_value(workflow()).unwrap();
        let receipt = Arc::new(SqliteBackendEventReceipt::new(self.store.clone()));
        let monitored = Arc::new(
            monitored_routes(
                &AgentRouteSource::Scenario(Arc::new(Scenario(AtomicUsize::new(0)))),
                &source,
                &NodePayloads::new(),
                clock.clone(),
                receipt,
            )
            .unwrap(),
        );
        let origin = self
            .catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::User,
                name: "simple".into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap()
            .candidate
            .origin_id;
        let wid = WorkflowId::new("simple").unwrap();
        let factory = Arc::new(InlineCatalogFactory {
            catalog: self.catalog.clone(),
            selectors: [("simple".into(), (origin.clone(), wid.clone()))].into(),
            plugins: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
            ports: InlineDispatchPorts {
                clock: clock.clone(),
                monitored: monitored.clone(),
                monitored_factory: None,
                output: Arc::new(UnroutedOutput),
                projector: Arc::new(UnroutedOutput),
                plugin_resolver: None,
                plugin_executor: None,
                distributed: None,
                inputs: BTreeMap::new(),
            },
        });
        let ports = default_builtin_ports(LocalHostConfig {
            root: self.root.clone(),
            home: self.root.clone(),
            executable: self.root.join("unused"),
            store: self.store.clone(),
            clock: clock.clone(),
            stores: vec![],
            admission: Arc::new(|| {
                Ok(
                    PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                        .unwrap(),
                )
            }),
            grants: [((origin, wid), Default::default())].into(),
        });
        let locks = locked.then(|| {
            let path = self.root.join(".noko/session-locks");
            std::fs::create_dir_all(&path).unwrap();
            Arc::new(SessionExecutionLockRegistry::new(
                noko_fsafe::Root::open(&path, true, None).unwrap(),
                self.root.join("runtime-message-log.sqlite"),
            ))
        });
        let (provider, _) = catalog_provider(
            factory,
            Arc::new(ServerNativeHost::new(BTreeMap::new())),
            ports,
            ProviderControls {
                local_routes: true,
                locks,
                direct_driver: Some(
                    DirectDriverRegistration::new("test/monitored".into(), monitored).unwrap(),
                ),
            },
        )
        .unwrap();
        let result = provider
            .execute_workflow(
                &ExecutionPrincipal::for_test("fixture-owner", Scope::Operate, true),
                ExecuteWorkflowInput {
                    topic: None,
                    workflow_name: "simple".into(),
                    runtime_variables: None,
                    instance_identity: None,
                    node_patch: None,
                    max_steps: None,
                    max_concurrency: None,
                    max_loop_iterations: None,
                    disable_default_loop_guard: None,
                    default_timeout_ms: None,
                    bot_id: None,
                    stall_recovery: None,
                },
            )
            .await
            .unwrap();
        let snapshot = self
            .store
            .load(&SessionId::new(&result.session_id).unwrap())
            .unwrap();
        assert_eq!(snapshot.executions.len(), 2);
        assert!(
            snapshot
                .executions
                .iter()
                .all(|e| e.accepted_output.is_some())
        );
        result.session_id
    }
}
#[tokio::test]
async fn catalog_provider_with_locks_and_direct_driver_is_claimed() {
    let f = Fixture::new();
    let id = f.launch(true).await;
    assert!(f.count("workflow_session_claims", Some(&id)) > 0);
    assert!(f.count("workflow_attempt_proofs", Some(&id)) > 0);
}
#[tokio::test]
async fn catalog_provider_without_locks_is_unclaimed() {
    let f = Fixture::new();
    let id = f.launch(false).await;
    assert_eq!(f.count("workflow_session_claims", Some(&id)), 0);
}
#[test]
fn agent_route_rejects_template_before_session() {
    let f = Fixture::new();
    let source: AuthoredWorkflow = serde_json::from_value(workflow()).unwrap();
    let host = AgentRouteHost {
        executor: Arc::new(ScriptedExecutor::default()),
        env: BTreeMap::new(),
        working_dir: f.root.clone(),
        clock: Arc::new(SystemClock),
        default_deadline: Duration::from_secs(1),
        cleanup_timeout: Duration::from_secs(1),
        teardown_timeout: Duration::from_secs(1),
        resume_vendor_session: None,
        tool_kind_grants: Default::default(),
        sessions: Default::default(),
    };
    let payloads = NodePayloads::from([(
        NodeId::new("one").unwrap(),
        json!({"executionBackend":"codex-agent", "promptTemplate":"{{input}}"}),
    )]);
    assert!(
        monitored_routes(
            &AgentRouteSource::Agents(Arc::new(host)),
            &source,
            &payloads,
            Arc::new(SystemClock),
            Arc::new(SqliteBackendEventReceipt::new(f.store.clone()))
        )
        .is_err()
    );
    assert_eq!(f.count("workflow_runtime_snapshots", None), 0);
}
#[tokio::test]
async fn sqlite_receipt_requires_attempt_identity() {
    let f = Fixture::new();
    let receipt = SqliteBackendEventReceipt::new(f.store.clone());
    let event = ObservedBackendEvent {
        kind: "agent".into(),
        is_heartbeat: false,
        backend_session_id: None,
        streamed_text_delta: None,
        payload: Value::Null,
        observed_at: chrono::Utc::now(),
    };
    assert_eq!(
        receipt.persist(&event).await.unwrap_err().0,
        "backend event receipt requires attempt identity"
    );
}

#[allow(dead_code)]
mod composition_mocks {
    use async_graphql::async_trait::async_trait;
    use http::HeaderMap;
    use noko_graphql::{
        Scope,
        plugin::{Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider},
        registry::{
            ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow,
            RegistryPrincipal, SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState,
            WorkflowFilter, WorkflowMutationPayload, WorkflowRegistryEntry,
            WorkflowRegistryErrorCode, WorkflowRegistryProvider, WorkflowTargetInput,
        },
        routine::RoutineProvider,
    };
    use noko_plugin::invocation::{InvocationId, PluginInvocationRegistry};
    use noko_server::{
        AuthenticatedPrincipal, PluginAuthentication, PrincipalSourceError, PrincipalSources,
    };

    use serde_json::Value;
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    };

    use noko_graphql::{
        configuration::*, console::*, definition::*, execution::*, handover::*, providers::*,
    };
    #[derive(Default)]
    struct Registry {
        seen: Mutex<Option<RegistryPrincipal>>,
    }

    #[derive(Default)]
    struct GraphPlugin {
        calls: AtomicUsize,
        revoke_on_run: Mutex<Option<(PluginInvocationRegistry, InvocationId)>>,
    }

    #[async_trait]
    impl PluginProvider for GraphPlugin {
        async fn list(&self, _: &PluginPrincipal) -> Result<Vec<Plugin>, PluginError> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            Ok(vec![])
        }

        async fn get(&self, _: &PluginPrincipal, id: &str) -> Result<Plugin, PluginError> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            Ok(Plugin {
                id: id.into(),
                enabled: true,
                actions: vec![],
                events: vec![],
                startup: vec![],
                logs: vec![],
            })
        }

        async fn set_enabled(
            &self,
            _: &PluginPrincipal,
            id: &str,
            _: bool,
        ) -> Result<Plugin, PluginError> {
            self.get(&PluginPrincipal::Host, id).await
        }

        async fn run(
            &self,
            _: &PluginPrincipal,
            _: &str,
            _: &str,
            _: &str,
            _: &[String],
        ) -> Result<PluginActionResult, PluginError> {
            self.calls.fetch_add(1, Ordering::Relaxed);
            if let Some((registry, id)) = self.revoke_on_run.lock().unwrap().take() {
                registry.revoke(id);
            }
            Ok(PluginActionResult {
                exit_code: 0,
                signaled: false,
                truncated: false,
            })
        }
    }

    #[async_trait]
    impl WorkflowRegistryProvider for Registry {
        async fn workflows(
            &self,
            principal: &RegistryPrincipal,
            _: WorkflowFilter,
        ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
            *self.seen.lock().unwrap() = Some(principal.clone());
            Ok(vec![])
        }

        async fn workflow(
            &self,
            _: &RegistryPrincipal,
            _: WorkflowTargetInput,
        ) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::WorkflowNotFound)
        }

        async fn register_mutable_workflow(
            &self,
            _: &RegistryPrincipal,
            _: RegisterWorkflow,
        ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::Forbidden)
        }

        async fn update_mutable_workflow(
            &self,
            _: &RegistryPrincipal,
            _: UpdateWorkflow,
        ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::Forbidden)
        }

        async fn delete_mutable_workflow(
            &self,
            _: &RegistryPrincipal,
            _: DeleteMutableWorkflowInput,
        ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::Forbidden)
        }

        async fn set_workflow_activation(
            &self,
            _: &RegistryPrincipal,
            _: SetWorkflowActivationInput,
            _: WorkflowActivationState,
        ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::Forbidden)
        }

        async fn consolidate_workflows(
            &self,
            _: &RegistryPrincipal,
            _: ConsolidateWorkflowsInput,
        ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
            Err(WorkflowRegistryErrorCode::Forbidden)
        }
    }

    struct Sources;
    #[async_trait]
    impl PrincipalSources for Sources {
        async fn plugin_token(&self, _: &str) -> PluginAuthentication {
            PluginAuthentication::Unrecognized
        }
        async fn client_token(
            &self,
            token: &str,
        ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
            let scope = match token {
                "operate" => Scope::Operate,
                "read" => Scope::Read,
                _ => return Ok(None),
            };
            Ok(Some(AuthenticatedPrincipal {
                id: "fixture".into(),
                scope,
                authoring: false,
            }))
        }
        async fn browser_session(
            &self,
            _: &HeaderMap,
        ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
            Ok(Some(AuthenticatedPrincipal {
                id: "browser".into(),
                scope: Scope::Operate,
                authoring: false,
            }))
        }
    }

    #[derive(Default)]
    struct Provider(AtomicUsize, Mutex<Vec<RegistryPrincipal>>);
    #[async_trait]
    impl TaskHandoverProvider for Provider {
        async fn task_handover(
            &self,
            principal: &RegistryPrincipal,
            _: String,
            _: Option<String>,
        ) -> Result<Option<HandoverPacket>, HandoverErrorCode> {
            self.1.lock().unwrap().push(principal.clone());
            Err(HandoverErrorCode::NotFound)
        }
        async fn tasks_awaiting_handover(
            &self,
            _: &RegistryPrincipal,
            _: Option<Vec<String>>,
        ) -> Result<Vec<TaskHandoverSummary>, HandoverErrorCode> {
            Ok(vec![])
        }
        async fn request_task_handover(
            &self,
            _: &RegistryPrincipal,
            _: RequestTaskHandoverInput,
        ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
            Err(HandoverErrorCode::Conflict)
        }
        async fn answer_task(
            &self,
            _: &RegistryPrincipal,
            _: AnswerTaskInput,
        ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(TaskHandoverMutationPayload::default())
        }
        async fn takeover_task(
            &self,
            _: &RegistryPrincipal,
            _: TakeoverTaskInput,
        ) -> Result<TakeoverTaskPayload, HandoverErrorCode> {
            Err(HandoverErrorCode::Unauthorized)
        }
        async fn heartbeat_attempt(
            &self,
            _: &RegistryPrincipal,
            _: String,
            _: String,
        ) -> Result<LeaseStatePayload, HandoverErrorCode> {
            Err(HandoverErrorCode::Internal)
        }
        async fn report_attempt(
            &self,
            principal: &RegistryPrincipal,
            _: ReportAttemptInput,
        ) -> Result<ReportAttemptPayload, HandoverErrorCode> {
            self.1.lock().unwrap().push(principal.clone());
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(ReportAttemptPayload::default())
        }
    }

    struct Authority(Mutex<Vec<String>>);
    impl DefinitionAuthority for Authority {
        fn resolve(&self, principal: &DefinitionPrincipal, _: &str) -> Option<String> {
            self.0.lock().unwrap().push(principal.id.clone());
            Some("fixture".into())
        }
        fn project(&self, _: &DefinitionPrincipal, value: &Value) -> Option<Value> {
            Some(value.clone())
        }
        fn validate(&self, _: &str, _: &Value) -> bool {
            true
        }
        fn edit(&self, _: &str, value: &Value, _: DefinitionEdit<'_>) -> Option<Value> {
            Some(value.clone())
        }
    }
    struct Console;
    #[async_trait]
    impl ConsoleProvider for Console {
        async fn instances(&self) -> Result<ConsoleInstances, ()> {
            Ok(ConsoleInstances {
                profile: "fixture".into(),
                revision: 1,
                items: vec![],
            })
        }
        async fn overview(&self) -> Result<OpsOverview, ()> {
            Err(())
        }
    }
    struct Config;
    #[async_trait]
    impl ConfigurationProvider for Config {
        async fn configuration(&self) -> Result<ConfigurationView, ConfigurationError> {
            Err(ConfigurationError::Unavailable)
        }
        async fn mutate(
            &self,
            _: ConfigurationOperation,
        ) -> Result<ConfigurationResult, ConfigurationError> {
            Err(ConfigurationError::Unavailable)
        }
    }
    #[derive(Default)]
    pub(super) struct Domains(Mutex<Vec<DomainCall>>);

    #[derive(Clone, Debug)]
    struct DomainCall {
        root: &'static str,
        id: String,
        scope: Scope,
        locally_trusted: bool,
    }

    fn origin() -> BotOrigin {
        BotOrigin {
            remote: "local".into(),
            server_id: Some("fixture-server-id".into()),
            server_name: Some("Fixture".into()),
            verified: true,
            connection: "local".into(),
            observed_at: "2026-12-01T04:00:00Z".into(),
        }
    }

    fn providers_list() -> ProviderListPayload {
        ProviderListPayload {
            providers: vec![],
            origin: Some(origin()),
        }
    }

    impl Domains {
        fn observe(&self, root: &'static str, principal: &BotPrincipal) {
            self.0.lock().unwrap().push(DomainCall {
                root,
                id: principal.id.clone(),
                scope: principal.scope,
                locally_trusted: principal.locally_trusted,
            });
        }
    }

    #[async_trait]
    impl ProvidersProvider for Domains {
        async fn model_catalog(
            &self,
            _principal: &BotPrincipal,
            _provider_instance_id: Option<String>,
        ) -> Result<ModelCatalogPayload, ProviderError> {
            unreachable!("unexpected fixture dispatch: model_catalog")
        }
        async fn providers(
            &self,
            principal: &BotPrincipal,
        ) -> Result<ProviderListPayload, ProviderError> {
            self.observe("providers", principal);
            Ok(providers_list())
        }
        async fn provider(
            &self,
            _principal: &BotPrincipal,
            _instance_id: String,
        ) -> Result<ProviderPayload, ProviderError> {
            unreachable!("unexpected fixture dispatch: provider")
        }
        async fn refresh_providers(
            &self,
            principal: &BotPrincipal,
            input: RefreshProvidersInput,
        ) -> Result<ProviderListPayload, ProviderError> {
            assert_eq!(input.instance_id.as_deref(), Some("fixture-provider"));
            self.observe("refreshProviders", principal);
            Ok(providers_list())
        }
        async fn save_provider_instance(
            &self,
            _principal: &BotPrincipal,
            _input: SaveProviderInstanceInput,
        ) -> Result<ProviderPayload, ProviderError> {
            unreachable!("unexpected fixture dispatch: save_provider_instance")
        }
        async fn remove_provider_instance(
            &self,
            _principal: &BotPrincipal,
            _input: RemoveProviderInstanceInput,
        ) -> Result<ProviderListPayload, ProviderError> {
            unreachable!("unexpected fixture dispatch: remove_provider_instance")
        }
    }

    pub(super) fn bundle(
        f: &super::Fixture,
        factory: Arc<super::InlineCatalogFactory>,
    ) -> noko_graphql::GraphqlProviderBundle {
        noko_graphql::GraphqlProviderBundle {
            registry: Arc::new(Registry::default()),
            plugins: Arc::new(GraphPlugin::default()),
            routines: Arc::new(RoutineProvider::new(
                f.store.clone(),
                f.root.join("events"),
                f.root.to_str().unwrap().into(),
                None,
                None,
            )),
            definition: Arc::new(DefinitionProvider::new(
                f.store.clone(),
                Arc::new(Authority(Mutex::new(vec![]))),
            )),
            handover: Arc::new(Provider::default()),
            execution: Arc::new(SqliteExecutionProvider::new(
                f.store.clone(),
                factory,
                Arc::new(noko_clock::SystemClock),
            )),
            console: Arc::new(Console),
            configuration: Arc::new(Config),
            providers: Arc::new(Domains::default()),
        }
    }
    pub(super) fn principals() -> Arc<dyn PrincipalSources> {
        Arc::new(Sources)
    }
}

struct FixtureOutput;
impl noko_runner::runner::dispatch::MonitoredOutput for FixtureOutput {
    fn validate_and_stage(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        output: Value,
    ) -> Result<noko_runner::runner::execution::StagedStepOutput, String> {
        Ok(noko_runner::runner::execution::StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        _: &noko_session::SessionSnapshot,
        _: &noko_session::StepExecution,
    ) -> Result<Option<noko_workflow::model::StepId>, String> {
        Ok((step.step.id.as_str() == "one")
            .then(|| noko_workflow::model::StepId::new("two").unwrap()))
    }
}
impl Fixture {
    fn application_provider(
        &self,
        locked: bool,
        direct: bool,
    ) -> Arc<noko_graphql::execution::SqliteExecutionProvider> {
        let clock = Arc::new(SystemClock);
        let source: AuthoredWorkflow = serde_json::from_value(workflow()).unwrap();
        let receipt = Arc::new(SqliteBackendEventReceipt::new(self.store.clone()));
        let mut monitored = monitored_routes(
            &AgentRouteSource::Scenario(Arc::new(Scenario(AtomicUsize::new(0)))),
            &source,
            &NodePayloads::new(),
            clock.clone(),
            receipt,
        )
        .unwrap();
        monitored.output = Arc::new(FixtureOutput);
        let monitored = Arc::new(monitored);
        let origin = self
            .catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::User,
                name: "simple".into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap()
            .candidate
            .origin_id;
        let wid = WorkflowId::new("simple").unwrap();
        let factory = Arc::new(InlineCatalogFactory {
            catalog: self.catalog.clone(),
            selectors: [("simple".into(), (origin.clone(), wid.clone()))].into(),
            plugins: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
            ports: InlineDispatchPorts {
                clock: clock.clone(),
                monitored: monitored.clone(),
                monitored_factory: None,
                output: Arc::new(FixtureOutput),
                projector: Arc::new(UnroutedOutput),
                plugin_resolver: None,
                plugin_executor: None,
                distributed: None,
                inputs: BTreeMap::new(),
            },
        });
        let ports = default_builtin_ports(LocalHostConfig {
            root: self.root.clone(),
            home: self.root.clone(),
            executable: self.root.join("unused"),
            store: self.store.clone(),
            clock: clock.clone(),
            stores: vec![],
            admission: Arc::new(|| {
                Ok(
                    PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                        .unwrap(),
                )
            }),
            grants: [((origin, wid), Default::default())].into(),
        });

        let locks = locked.then(|| {
            let path = self.root.join(".noko/session-locks");
            std::fs::create_dir_all(&path).unwrap();
            Arc::new(SessionExecutionLockRegistry::new(
                noko_fsafe::Root::open(&path, true, None).unwrap(),
                self.root.join("runtime-message-log.sqlite"),
            ))
        });
        let providers = composition_mocks::bundle(self, factory.clone());
        let controls = if locked || direct {
            ProviderControls {
                local_routes: true,
                locks,
                direct_driver: direct.then(|| {
                    DirectDriverRegistration::new("test/monitored".into(), monitored).unwrap()
                }),
            }
        } else {
            ProviderControls::default()
        };
        let (_, provider) = noko_server::HttpApplication::with_catalog_execution_controls(
            noko_server::builtin_execution::CatalogServerPorts {
                profile: noko_graphql::HostSurfaceProfile::ServeBrowser,
                providers,
                factory,
                native: noko_server::builtin_execution::NativeServerConfig {
                    nodes: BTreeMap::new(),
                    inventory: noko_sandbox::ContainerInventory::default(),
                    default_container: noko_sandbox::DefaultContainerOverrides::default(),
                    #[cfg(target_os = "linux")]
                    linux_brokers: BTreeMap::new(),
                },
                builtins: ports,
                restricted_machine: false,
                admission: noko_server::ServerAdmission {
                    authority: "localhost".into(),
                    origin: "http://localhost".into(),
                    csrf_token: b"fixture".to_vec(),
                    anonymous_scope: Some(Scope::Read),
                },
                principals: composition_mocks::principals(),
                identity: noko_server::ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture")
                    .unwrap(),
            },
            controls,
        )
        .unwrap();
        provider
    }
    async fn application_launch(&self, locked: bool, direct: bool) -> String {
        self.application_provider(locked, direct)
            .execute_workflow(
                &ExecutionPrincipal::for_test("fixture-owner", Scope::Operate, true),
                ExecuteWorkflowInput {
                    topic: None,
                    workflow_name: "simple".into(),
                    runtime_variables: None,
                    instance_identity: None,
                    node_patch: None,
                    max_steps: None,
                    max_concurrency: None,
                    max_loop_iterations: None,
                    disable_default_loop_guard: None,
                    default_timeout_ms: None,
                    bot_id: None,
                    stall_recovery: None,
                },
            )
            .await
            .unwrap()
            .session_id
    }
    fn outputs(&self, id: &str) -> Vec<Value> {
        self.store
            .load(&SessionId::new(id).unwrap())
            .unwrap()
            .executions
            .into_iter()
            .map(|e| e.accepted_output.unwrap())
            .collect()
    }
}
#[tokio::test]
async fn catalog_launch_with_locks_and_direct_driver_is_claimed() {
    let f = Fixture::new();
    let id = f.application_launch(true, true).await;
    assert!(f.count("workflow_session_claims", Some(&id)) > 0);
    assert!(f.count("workflow_attempt_proofs", Some(&id)) > 0);
}
#[tokio::test]
async fn catalog_launch_without_locks_is_unchanged() {
    let inline = Fixture::new();
    let expected_id = inline.launch(false).await;
    let f = Fixture::new();
    let id = f.application_launch(false, false).await;
    assert_eq!(f.count("workflow_session_claims", Some(&id)), 0);
    assert_eq!(f.outputs(&id), inline.outputs(&expected_id));
}
#[tokio::test]
async fn catalog_resume_without_locks_fails_closed() {
    let control = Fixture::new();
    let control_id = control.application_launch(true, true).await;
    let control_sid = SessionId::new(&control_id).unwrap();
    let mut control_snapshot = control.store.load(&control_sid).unwrap();
    control_snapshot.status = noko_session::SessionStatus::Suspended;
    control.store.save(&control_snapshot).unwrap();
    let control_result = control
        .application_provider(true, true)
        .resume_session(
            &ExecutionPrincipal::for_test("fixture-owner", Scope::Operate, true),
            noko_graphql::execution::ResumeSessionInput {
                workflow_id: "simple".into(),
                session_id: control_id,
                manager_session_id: None,
            },
        )
        .await;
    assert!(
        control_result.is_ok(),
        "locked control rejected: {:?}",
        control_result.err()
    );
    let f = Fixture::new();
    let id = f.application_launch(true, true).await;
    let sid = SessionId::new(&id).unwrap();
    let mut snapshot = f.store.load(&sid).unwrap();
    snapshot.status = noko_session::SessionStatus::Suspended;
    f.store.save(&snapshot).unwrap();
    let before = f.count("workflow_attempt_proofs", Some(&id));
    let rejection = f
        .application_provider(false, true)
        .resume_session(
            &ExecutionPrincipal::for_test("fixture-owner", Scope::Operate, true),
            noko_graphql::execution::ResumeSessionInput {
                workflow_id: "simple".into(),
                session_id: id.clone(),
                manager_session_id: None,
            },
        )
        .await
        .err()
        .expect("resume must fail closed");
    assert_eq!(rejection.code, "SESSION_CONTROL_UNAVAILABLE");
    assert_eq!(f.count("workflow_attempt_proofs", Some(&id)), before);
}
