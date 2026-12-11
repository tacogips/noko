use super::super::{BuiltinPorts, WorkflowGrants};
use noko_adapter::workflow_plugin::data::{DataConfig, DataConfigProvider};
use noko_clock::Clock;
use noko_graphql::execution::ExecutionRejection;
use noko_plugin::{
    invocation::PluginInvocationRegistry, launcher::PluginLaunchHost, lifecycle::PluginAdmission,
    registry::PluginStore,
};
use noko_publicweb::{
    browser::{BrowserBridge, BrowserError, GuardedFetch, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_runner::runner::{dispatch::MonitoredOutput, execution::StagedStepOutput};
use noko_session::{
    AdapterError, Attachment, AttachmentProjector, PluginExecutionRequest, ProjectedAttachment,
    ProjectionError, SessionSnapshot, StepExecution,
};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::{StepId, WorkflowId},
    validate::ValidatedStep,
};
use serde_json::Value;
use std::{
    collections::BTreeMap, future::Future, path::PathBuf, pin::Pin, sync::Arc, time::Duration,
};
use tokio_util::sync::CancellationToken;

pub struct DenyDataConfig;
impl DataConfigProvider for DenyDataConfig {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        Err(AdapterError("data configuration unavailable".into()))
    }
}
#[derive(Clone)]
pub struct NoHostFetch;
impl GuardedFetch for NoHostFetch {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async { Err(FetchError::InvalidOptions) })
    }
}
#[derive(Clone)]
pub struct NoHostBrowser;
impl BrowserBridge for NoHostBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        Box::pin(async { Err(BrowserError::Unavailable) })
    }
}
pub struct UnroutedOutput;
impl MonitoredOutput for UnroutedOutput {
    fn validate_and_stage(&self, _: &ValidatedStep, _: Value) -> Result<StagedStepOutput, String> {
        Err("local route publication required".into())
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Err("local route publication required".into())
    }
}
impl AttachmentProjector for UnroutedOutput {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        Err(ProjectionError::InvalidAttachment)
    }
}
pub const LOCAL_DATA_BUILTINS: [&str; 5] = [
    "noko/json-route",
    "noko/json-compose",
    "noko/array-batch",
    "noko/json-transform",
    "noko/array-select",
];
pub struct LocalHostConfig {
    pub root: PathBuf,
    pub home: PathBuf,
    pub executable: PathBuf,
    pub store: Arc<SqliteStore>,
    pub clock: Arc<dyn Clock>,
    pub stores: Vec<Arc<PluginStore>>,
    pub admission: Arc<dyn Fn() -> Result<PluginAdmission, ExecutionRejection> + Send + Sync>,
    pub grants: BTreeMap<(String, WorkflowId), WorkflowGrants>,
}
pub fn default_builtin_ports(c: LocalHostConfig) -> BuiltinPorts<NoHostFetch, NoHostBrowser> {
    let root = c.root.clone();
    let home = c.home;
    let executable = c.executable;
    BuiltinPorts {
        root: c.root,
        grants: c.grants,
        command: None,
        data_config: Arc::new(DenyDataConfig),
        store: c.store,
        clock: c.clock,
        fetcher: NoHostFetch,
        browser: NoHostBrowser,
        discovery_providers: vec![],
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(30),
        stores: c.stores,
        admission: c.admission,
        launch: Arc::new(move || PluginLaunchHost {
            app_root: root.clone(),
            owner_home: home.clone(),
            worker_executable: executable.clone(),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(noko_adapter::x_workflow::XWorkflowCommand),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(300),
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
    }
}
