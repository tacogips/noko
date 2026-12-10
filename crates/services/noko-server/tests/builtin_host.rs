#![cfg(unix)]
use noko_adapter::workflow_plugin::{
    WorkflowCommand,
    data::{DataConfig, DataConfigProvider},
};
use noko_clock::SystemClock;
use noko_graphql::execution::BuiltinDispatchHost;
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
use noko_server::builtin_execution::{BuiltinPorts, ServerBuiltinHost, WorkflowGrants};
use noko_session::{AdapterError, PluginExecutionRequest};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{WorkflowDefinition, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::ValidatedWorkflow,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap, future::Future, path::PathBuf, pin::Pin, sync::Arc, time::Duration,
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
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoBrowser;
impl BrowserBridge for NoBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        unreachable!()
    }
}
fn ports(root: PathBuf, store: Arc<SqliteStore>) -> BuiltinPorts<NoNetwork, NoBrowser> {
    let launch_root = root.clone();
    BuiltinPorts {
        root,
        grants: BTreeMap::new(),
        command: None,
        data_config: Arc::new(Config),
        store,
        clock: Arc::new(SystemClock),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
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
    }
}
fn workflow(id: &str) -> ValidatedWorkflow {
    ValidatedWorkflow {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":id,"nodes":[]})).unwrap(),
        )
        .unwrap(),
        steps: vec![],
        dynamic_child_step_budget: None,
    }
}
#[test]
fn trusted_root_and_grants_are_checked_per_workflow() {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(ServerBuiltinHost::new(ports(root.clone(), store.clone())).is_err());
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let ambiguous_root = root.clone();
    let ambiguous_store = store.clone();
    let mut config = ports(root, store);
    config.grants.insert(
        ("origin".into(), WorkflowId::new("permitted").unwrap()),
        WorkflowGrants {
            caller_ceiling: ScopeSet::new(["workflows:read"]).unwrap(),
            ..Default::default()
        },
    );
    config.grants.insert(
        ("other-origin".into(), WorkflowId::new("permitted").unwrap()),
        WorkflowGrants::default(),
    );
    let ambiguous = ServerBuiltinHost::new(config).ok().unwrap();
    assert!(ambiguous.bind(&workflow("permitted")).is_err());

    let mut config = ports(ambiguous_root, ambiguous_store);
    config.grants.insert(
        ("origin".into(), WorkflowId::new("permitted").unwrap()),
        WorkflowGrants {
            caller_ceiling: ScopeSet::new(["workflows:read"]).unwrap(),
            ..Default::default()
        },
    );
    let host = ServerBuiltinHost::new(config).ok().unwrap();
    assert!(host.bind(&workflow("other")).is_err());
    let bound = host.bind(&workflow("permitted")).ok().unwrap();
    assert_eq!(bound.workflow_id.as_str(), "permitted");
    assert!(bound.caller_ceiling.contains("workflows:read"));
    assert!(!bound.caller_ceiling.contains("workflows:write"));
}

#[path = "builtin_host/deadline.rs"]
mod deadline;

#[path = "builtin_host/handover.rs"]
mod handover;

#[path = "builtin_host/persona.rs"]
mod persona;

#[path = "builtin_host/persona_router.rs"]
mod persona_router;

#[path = "builtin_host/chat_reply.rs"]
mod chat_reply;

#[path = "builtin_host/callee.rs"]
mod callee;

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_HOME_ASSISTANT=1 and a dedicated read-only test entity"]
async fn live_home_assistant_read_only() {
    use noko_server::builtin_execution::HomeAssistantGrant;
    use noko_session::{PluginAuthoredContext, PluginExecutor};
    use noko_workflow::model::PluginId;

    fn required(name: &str) -> String {
        std::env::var(name)
            .ok()
            .filter(|value| !value.trim().is_empty())
            .unwrap_or_else(|| panic!("{name} must be supplied and nonempty"))
    }
    assert!(
        std::env::var("NOKO_TEST_LIVE_HOME_ASSISTANT").as_deref() == Ok("1"),
        "live Home Assistant requires NOKO_TEST_LIVE_HOME_ASSISTANT=1"
    );
    let entity = required("NOKO_TEST_HOME_ASSISTANT_ENTITY");
    let origin = required("NOKO_TEST_HOME_ASSISTANT_URL");
    assert!(
        url::Url::parse(&origin).is_ok_and(|url| url.scheme() == "https"),
        "invalid Home Assistant smoke configuration; HTTPS is required"
    );
    let root = tempfile::tempdir().unwrap();
    let app = root.path().canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&app).unwrap()));
    let mut config = ports(app, store);
    let timeout = Duration::from_secs(10);
    config.timeout = timeout;
    let workflow = workflow("home-assistant-smoke");
    let id = &workflow.definition.authored().id;
    let plugin = "noko/home-assistant-read";
    config.grants.insert(
        ("smoke".into(), id.clone()),
        WorkflowGrants {
            caller_ceiling: ScopeSet::new([plugin]).unwrap(),
            home_assistant: Some(HomeAssistantGrant {
                origin,
                credential: required("NOKO_TEST_HOME_ASSISTANT_TOKEN"),
                entities: [entity.clone()].into(),
                services: Default::default(),
                allow_config: false,
                timeout,
            }),
            ..Default::default()
        },
    );
    let adapter = ServerBuiltinHost::new(config)
        .and_then(|host| host.bind(&workflow))
        .unwrap_or_else(|_| panic!("invalid Home Assistant smoke configuration"));
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new(plugin).unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "home-assistant-smoke".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let options = json!({"options":{"operation":"state","entityId":entity}});
    let result = tokio::time::timeout(
        timeout,
        adapter.execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: options.as_object(),
            },
            id,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Home Assistant read timed out"))
    .unwrap_or_else(|_| panic!("live Home Assistant read failed"));
    assert!(
        result.output["payload"]["homeAssistant"]["state"]["entity_id"] == entity,
        "live Home Assistant returned an unexpected state"
    );
}
