// Several independent test binaries include this shared module and use different helpers.
#![allow(dead_code)]
use noko_adapter::workflow_plugin::{
    WorkflowCommand,
    data::{DataConfig, DataConfigProvider},
};
use noko_clock::SystemClock;
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecuteWorkflowPayload, ExecutionFactory, ExecutionPrincipal,
        ExecutionProvider, ExecutionRejection, SqliteExecutionProvider,
    },
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::{BrowserBridge, BrowserError, GuardedFetch, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::{
    dispatch::MonitoredOutput,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_server::builtin_execution::{
    BuiltinPorts, InlineCatalogFactory, InlineDispatchPorts, ServerNativeHost, WorkflowGrants,
    catalog_execution_factory,
};
use noko_session::{
    AdapterError, Attachment, AttachmentProjector, PluginExecutionRequest, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStore, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{PluginCatalog, ValidatedStep},
};
use serde_json::Value;
use std::{
    collections::BTreeMap, future::Future, os::unix::fs::PermissionsExt, path::PathBuf, pin::Pin,
    sync::Arc, time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Config;
impl DataConfigProvider for Config {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        unreachable!()
    }
}
struct Commands;
impl WorkflowCommand for Commands {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
#[derive(Clone)]
pub struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        unreachable!("network is disabled")
    }
}
#[derive(Clone)]
pub struct NoBrowser;
impl BrowserBridge for NoBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        unreachable!("browser is disabled")
    }
}
struct Output;
impl AttachmentProjector for Output {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
impl StepExecutionDriver for Output {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a noko_session::ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}

pub struct CatalogFixture {
    _temp: tempfile::TempDir,
    pub root: PathBuf,
    pub store: Arc<SqliteStore>,
    catalog: Arc<Catalog>,
    allowed: Vec<String>,
    grants: WorkflowGrants,
    last_session: Option<String>,
    discovery_providers: Vec<noko_publicweb::discovery::providers::Provider>,
    discovery_credentials:
        Option<Arc<dyn noko_adapter::workflow_plugin::discovery::DiscoveryCredentials + Send>>,
    principal_id: String,
    sdk_allow_loopback_http: bool,
}
impl CatalogFixture {
    pub fn new() -> Self {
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
            allowed: vec!["noko/kv-set".into(), "noko/kv-get".into()],
            grants: WorkflowGrants::default(),
            last_session: None,
            discovery_providers: vec![],
            discovery_credentials: None,
            principal_id: "fixture-owner".into(),
            sdk_allow_loopback_http: false,
        }
    }
    pub fn write_workflow(&self, id: &str, json: Value) {
        let id = WorkflowId::new(id).unwrap();
        let dir = self.root.join("workflows").join(id.as_str());
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("workflow.json"),
            serde_json::to_vec(&json).unwrap(),
        )
        .unwrap();
    }
    pub fn allowed_plugins(mut self, ids: &[&str]) -> Self {
        self.allowed = ids.iter().map(|s| (*s).to_owned()).collect();
        self
    }
    pub fn allow_sdk_loopback(mut self) -> Self {
        self.sdk_allow_loopback_http = true;
        self
    }
    pub fn grants(mut self, grants: WorkflowGrants) -> Self {
        self.grants = grants;
        self
    }
    /// Sets the caller's host-scope ceiling, rather than a list of builtin IDs.
    pub fn caller_ceiling(mut self, scopes: &[&str]) -> Self {
        self.grants.caller_ceiling = ScopeSet::new(scopes.iter().copied()).unwrap();
        self
    }
    pub fn discovery(
        mut self,
        providers: Vec<noko_publicweb::discovery::providers::Provider>,
        credentials: Option<
            Arc<dyn noko_adapter::workflow_plugin::discovery::DiscoveryCredentials + Send>,
        >,
    ) -> Self {
        self.discovery_providers = providers;
        self.discovery_credentials = credentials;
        self
    }
    pub fn principal(mut self, id: &str) -> Self {
        self.principal_id = id.into();
        self
    }
    pub fn reopen(self) -> Self {
        let Self {
            _temp,
            root,
            store,
            catalog,
            allowed,
            grants,
            last_session,
            discovery_providers,
            discovery_credentials,
            principal_id,
            sdk_allow_loopback_http,
        } = self;
        assert_eq!(
            Arc::strong_count(&store),
            1,
            "store must have no other owners when reopened"
        );
        drop(store);
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        Self {
            _temp,
            root,
            store,
            catalog,
            allowed,
            grants,
            last_session,
            discovery_providers,
            discovery_credentials,
            principal_id,
            sdk_allow_loopback_http,
        }
    }
    pub fn factory(
        &self,
        id: &str,
        input: BTreeMap<String, Value>,
    ) -> Result<Arc<dyn ExecutionFactory>, ExecutionRejection> {
        self.factory_with_ports(id, input, NoNetwork, NoBrowser)
    }
    pub fn factory_with_ports<F, B>(
        &self,
        id: &str,
        input: BTreeMap<String, Value>,
        fetcher: F,
        browser: B,
    ) -> Result<Arc<dyn ExecutionFactory>, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        let wid = WorkflowId::new(id).unwrap();
        let origin = self
            .catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::User,
                name: id.into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap()
            .candidate
            .origin_id;
        let inline = Arc::new(InlineCatalogFactory {
            catalog: self.catalog.clone(),
            selectors: [(id.into(), (origin.clone(), wid.clone()))].into(),
            plugins: PluginCatalog {
                allowed: self
                    .allowed
                    .iter()
                    .map(|s| PluginId::new(s).unwrap())
                    .collect(),
            },
            actions: vec![],
            max_loop_iterations: 0,
            ports: InlineDispatchPorts {
                clock: Arc::new(SystemClock),
                monitored: Arc::new(Output),
                monitored_factory: None,
                output: Arc::new(Output),
                projector: Arc::new(Output),
                plugin_resolver: None,
                plugin_executor: None,
                distributed: None,
                inputs: input
                    .into_iter()
                    .map(|(node, value)| {
                        (
                            (origin.clone(), wid.clone(), NodeId::new(&node).unwrap()),
                            value,
                        )
                    })
                    .collect(),
            },
        });
        let root = self.root.clone();
        let launch_root = root.clone();
        let ports = BuiltinPorts {
            root,
            grants: [((origin, wid), self.grants.clone())].into(),
            command: None,
            data_config: Arc::new(Config),
            store: self.store.clone(),
            clock: Arc::new(SystemClock),
            fetcher,
            browser,
            discovery_providers: self.discovery_providers.clone(),
            sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
            sdk_allow_loopback_http: self.sdk_allow_loopback_http,
            discovery_credentials: self.discovery_credentials.clone(),
            web_timeout_ceiling: Duration::from_secs(1),
            stores: vec![],
            admission: Arc::new(|| {
                Ok(
                    PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                        .unwrap(),
                )
            }),
            launch: Arc::new(move || PluginLaunchHost {
                app_root: launch_root.clone(),
                owner_home: launch_root.clone(),
                worker_executable: launch_root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            }),
            bindings: Arc::new(Vec::new),
            commands: Arc::new(Commands),
            registry: PluginInvocationRegistry::new(),
            timeout: Duration::from_secs(1),
        };
        catalog_execution_factory(
            inline,
            Arc::new(ServerNativeHost::new(BTreeMap::new())),
            ports,
        )
    }
    pub async fn launch(
        &mut self,
        id: &str,
        input: BTreeMap<String, Value>,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        let factory = self.factory(id, input)?;
        let provider =
            SqliteExecutionProvider::new(self.store.clone(), factory, Arc::new(SystemClock))
                .with_local_routes();
        let principal = ExecutionPrincipal::for_test(&self.principal_id, Scope::Operate, true);
        let result = provider
            .execute_workflow(
                &principal,
                ExecuteWorkflowInput {
                    topic: None,
                    workflow_name: id.into(),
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
            .await?;
        self.last_session = Some(result.session_id.clone());
        Ok(result)
    }
    pub async fn launch_with_ports<F, B>(
        &mut self,
        id: &str,
        input: BTreeMap<String, Value>,
        fetcher: F,
        browser: B,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection>
    where
        F: GuardedFetch + Clone + Send + Sync + 'static,
        B: BrowserBridge + Clone + Send + Sync + 'static,
    {
        let factory = self.factory_with_ports(id, input, fetcher, browser)?;
        let provider =
            SqliteExecutionProvider::new(self.store.clone(), factory, Arc::new(SystemClock))
                .with_local_routes();
        let principal = ExecutionPrincipal::for_test(&self.principal_id, Scope::Operate, true);
        let result = provider
            .execute_workflow(
                &principal,
                ExecuteWorkflowInput {
                    topic: None,
                    workflow_name: id.into(),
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
            .await?;
        self.last_session = Some(result.session_id.clone());
        Ok(result)
    }
    pub fn failure_reasons(&self) -> Vec<String> {
        let ids: Vec<String> = self
            .store
            .transaction(|tx| {
                let mut stmt = tx
                    .connection()
                    .prepare("SELECT session_id FROM workflow_runtime_snapshots")
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                let rows = stmt
                    .query_map([], |row| row.get(0))
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                rows.collect::<Result<Vec<_>, _>>()
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .unwrap();
        ids.into_iter()
            .flat_map(|id| {
                self.store
                    .load(&SessionId::new(&id).unwrap())
                    .unwrap()
                    .executions
                    .into_iter()
                    .filter_map(|execution| execution.failure_reason)
            })
            .collect()
    }
    /// Failure reasons from the most recently persisted session, including failed launches.
    pub fn last_session_failure_reasons(&self) -> Vec<String> {
        let id: String = self
            .store
            .transaction(|tx| {
                tx.connection().query_row(
                "SELECT session_id FROM workflow_runtime_snapshots ORDER BY rowid DESC LIMIT 1",
                [], |row| row.get(0),
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .unwrap();
        self.store
            .load(&SessionId::new(&id).unwrap())
            .unwrap()
            .executions
            .into_iter()
            .filter_map(|execution| execution.failure_reason)
            .collect()
    }
    pub fn outputs(&self, step_id: &str) -> Vec<Value> {
        let snapshot = self
            .store
            .load(&SessionId::new(self.last_session.as_ref().unwrap()).unwrap())
            .unwrap();
        snapshot
            .executions
            .into_iter()
            .filter(|e| e.step_id.as_str() == step_id)
            .filter_map(|e| e.accepted_output)
            .collect()
    }
}
