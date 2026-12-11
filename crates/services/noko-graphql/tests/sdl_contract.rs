#![cfg(unix)]

use async_graphql::async_trait::async_trait;
use noko_graphql::{
    GraphqlProviderBundle, GraphqlSchema, HostSurfaceProfile,
    configuration::*,
    console::*,
    definition::*,
    execution::*,
    handover::*,
    plugin::{Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider},
    providers::*,
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
    routine::RoutineProvider,
};
use noko_plugin::invocation::{InvocationId, PluginInvocationRegistry};
use noko_store_sqlite::{SqliteStore, schema};
use serde_json::Value;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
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
struct Execution;
#[async_trait]
impl ExecutionProvider for Execution {
    async fn workflow_execution(
        &self,
        _: &ExecutionPrincipal,
        _: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        Ok(None)
    }
    async fn execute_workflow(
        &self,
        _: &ExecutionPrincipal,
        _: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        Err(rejection())
    }
    async fn rerun_session(
        &self,
        _: &ExecutionPrincipal,
        _: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        Err(rejection())
    }
    async fn resume_session(
        &self,
        _: &ExecutionPrincipal,
        _: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        Err(rejection())
    }
    async fn stop_session(
        &self,
        _: &ExecutionPrincipal,
        _: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        Err(rejection())
    }
    async fn continue_session(
        &self,
        _: &ExecutionPrincipal,
        _: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        Err(rejection())
    }
}
fn rejection() -> ExecutionRejection {
    ExecutionRejection {
        code: "fixture".into(),
        message: "fixture".into(),
    }
}

#[derive(Default)]
struct Mock {
    calls: Mutex<Vec<String>>,
}
fn sample() -> ProviderPayload {
    let origin = BotOrigin {
        remote: "trusted-remote".into(),
        server_id: None,
        server_name: None,
        verified: true,
        connection: "connected".into(),
        observed_at: "now".into(),
    };
    ProviderPayload {
        origin: Some(origin.clone()),
        provider: ProviderInstance {
            instance_id: "instance".into(),
            driver: "driver".into(),
            label: None,
            account: None,
            built_in: false,
            availability: None,
            authentication: None,
            version: None,
            failures: vec![],
            probed_at: None,
            models: vec![],
            origin,
        },
    }
}
#[async_trait]
impl ProvidersProvider for Mock {
    async fn model_catalog(
        &self,
        principal: &BotPrincipal,
        provider_instance_id: Option<String>,
    ) -> Result<ModelCatalogPayload, ProviderError> {
        assert!(provider_instance_id.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("model_catalog:{}", principal.id));
        Ok(ModelCatalogPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn providers(
        &self,
        principal: &BotPrincipal,
    ) -> Result<ProviderListPayload, ProviderError> {
        self.calls
            .lock()
            .unwrap()
            .push(format!("providers:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn provider(
        &self,
        principal: &BotPrincipal,
        instance_id: String,
    ) -> Result<ProviderPayload, ProviderError> {
        self.calls
            .lock()
            .unwrap()
            .push(format!("provider:{}", principal.id));
        if instance_id == "secret" {
            Err(ProviderError)
        } else {
            Ok(sample())
        }
    }
    async fn refresh_providers(
        &self,
        principal: &BotPrincipal,
        input: RefreshProvidersInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert!(input.instance_id.is_none() && input.remote.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("refresh_providers:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn save_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: SaveProviderInstanceInput,
    ) -> Result<ProviderPayload, ProviderError> {
        assert_eq!(input.instance_id, "x");
        self.calls
            .lock()
            .unwrap()
            .push(format!("save_provider_instance:{}", principal.id));
        Ok(sample())
    }
    async fn remove_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: RemoveProviderInstanceInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert_eq!(input.instance_id, "x");
        self.calls
            .lock()
            .unwrap()
            .push(format!("remove_provider_instance:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
}

struct TempRoot(PathBuf);
impl TempRoot {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("noko-sdl-contract-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        Self(path.canonicalize().unwrap())
    }
}
impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn compare(name: &str, actual: &str) {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/contracts")
        .join(format!("graphql-{name}.sdl"));
    if std::env::var_os("NOKO_BLESS_CONTRACTS").as_deref() == Some(std::ffi::OsStr::new("1")) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, actual).unwrap();
        return;
    }
    let expected =
        fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    if expected != actual {
        let temp = TempRoot::new();
        let before = temp.0.join("expected");
        let after = temp.0.join("actual");
        fs::write(&before, expected).expect("expected SDL");
        fs::write(&after, actual).expect("actual SDL");
        let output = std::process::Command::new("diff")
            .args(["-u", "--label", name, "--label", "live"])
            .arg(before)
            .arg(after)
            .output()
            .expect("run diff");
        panic!(
            "GraphQL SDL contract differs:\n{}",
            String::from_utf8_lossy(&output.stdout)
        );
    }
}

#[test]
fn mounted_schema_contracts() {
    let root = TempRoot::new();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root.0).unwrap()));
    let routines = Arc::new(RoutineProvider::new(
        store.clone(),
        root.0.join("events"),
        root.0.to_str().unwrap().to_owned(),
        None,
        None,
    ));
    let registry = Arc::new(Registry::default());
    let plugins = Arc::new(GraphPlugin::default());
    let definition = Arc::new(DefinitionProvider::new(
        store,
        Arc::new(Authority(Mutex::new(vec![]))),
    ));
    for (name, profile) in [
        ("serve-machine", HostSurfaceProfile::ServeMachine),
        ("serve-browser", HostSurfaceProfile::ServeBrowser),
        ("cli-library", HostSurfaceProfile::CliLibrary),
        ("noko-app", HostSurfaceProfile::NokoApp),
    ] {
        compare(
            &format!("registry-{name}"),
            &GraphqlSchema::new(profile, registry.clone()).sdl(),
        );
        compare(
            &format!("plugins-{name}"),
            &GraphqlSchema::with_plugins(profile, registry.clone(), plugins.clone()).sdl(),
        );
        compare(
            &format!("routines-{name}"),
            &GraphqlSchema::with_routines(
                profile,
                registry.clone(),
                plugins.clone(),
                routines.clone(),
                false,
            )
            .sdl(),
        );
        compare(
            &format!("full-{name}"),
            &GraphqlSchema::with_full_providers(
                profile,
                GraphqlProviderBundle {
                    registry: registry.clone(),
                    plugins: plugins.clone(),
                    routines: routines.clone(),
                    definition: definition.clone(),
                    handover: Arc::new(Provider::default()),
                    execution: Arc::new(Execution),
                    console: Arc::new(Console),
                    configuration: Arc::new(Config),
                    providers: Arc::new(Mock::default()),
                },
                false,
            )
            .sdl(),
        );
        compare(
            &format!("profiled-{name}"),
            &GraphqlSchema::with_domains(
                profile,
                registry.clone(),
                plugins.clone(),
                routines.clone(),
                definition.clone(),
                Arc::new(Provider::default()),
                Arc::new(Execution),
                Arc::new(Console),
                Arc::new(Config),
                false,
            )
            .sdl(),
        );
    }
}
