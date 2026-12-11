#![cfg(unix)]

#[path = "phase6_domains_http/inline_builtin.rs"]
mod inline_builtin;

#[path = "phase6_domains_http/execution_routes.rs"]
mod execution_routes;
#[path = "phase6_domains_http/full_profiles.rs"]
mod full_profiles;
use async_graphql::{Request, async_trait::async_trait};
use http::HeaderMap;
use noko_graphql::{
    Domain, GraphqlSchema, HostSurfaceProfile, RootKind, Scope,
    plugin::{Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider},
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
    routine::RoutineProvider,
};
use noko_plugin::invocation::{InvocationId, PluginInvocationRegistry};
use noko_server::{
    AuthenticatedPrincipal, ConnectionLimits, HttpApplication, PluginAuthentication,
    PrincipalSourceError, PrincipalSources, ServerAdmission, ServerIdentity, serve,
};
use noko_store_sqlite::{SqliteStore, schema};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    os::unix::fs::PermissionsExt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use tokio_util::sync::CancellationToken;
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

use noko_graphql::{configuration::*, console::*, definition::*, execution::*, handover::*};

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

#[tokio::test]
async fn assembled_profiles_and_http_identity() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let routines = Arc::new(RoutineProvider::new(
        store.clone(),
        root.join("events"),
        root.to_str().unwrap().to_owned(),
        None,
        None,
    ));
    let registry = Arc::new(Registry::default());
    let plugins = Arc::new(GraphPlugin::default());
    let authority = Arc::new(Authority(Mutex::new(vec![])));
    let definition = Arc::new(DefinitionProvider::new(store, authority.clone()));
    let handover = Arc::new(Provider::default());
    let build = |profile| {
        Arc::new(GraphqlSchema::with_domains(
            profile,
            registry.clone(),
            plugins.clone(),
            routines.clone(),
            definition.clone(),
            handover.clone(),
            Arc::new(Execution),
            Arc::new(Console),
            Arc::new(Config),
            false,
        ))
    };
    for (profile, routine, handover, console, execution) in [
        (HostSurfaceProfile::ServeMachine, true, true, false, true),
        (HostSurfaceProfile::ServeBrowser, false, true, true, true),
        (HostSurfaceProfile::CliLibrary, true, true, false, true),
        (HostSurfaceProfile::NokoApp, true, false, true, true),
    ] {
        let graph = build(profile);
        let caller = noko_graphql::GraphqlPrincipal::Host(noko_graphql::HostPrincipal {
            scope: Scope::Read,
            registry: RegistryPrincipal {
                id: "fixture".into(),
                locally_trusted: false,
                authoring: false,
            },
            authenticated: true,
            client_credential: true,
        });
        let response = graph.execute_as(
            0,
            Request::new("{ query: __type(name: \"Query\") { fields { name } } mutation: __type(name: \"Mutation\") { fields { name } } }"),
            caller,
        ).await.unwrap();
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        let data = response.data.into_json().unwrap();
        let actual: BTreeSet<_> = [("query", RootKind::Query), ("mutation", RootKind::Mutation)]
            .into_iter()
            .flat_map(|(key, kind)| {
                data[key]["fields"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(move |field| (kind, field["name"].as_str().unwrap().to_owned()))
            })
            .collect();
        let expected: BTreeSet<_> = profile
            .roots()
            .filter(|field| {
                !matches!(
                    field.domain,
                    Domain::BotsCatalogPairingRemotes | Domain::Ask
                )
            })
            .map(|field| (field.kind, field.name.to_owned()))
            .collect();
        assert_eq!(actual, expected, "{profile:?}");
        let sdl = graph.sdl();
        for (field, expected) in [
            ("routines(", routine),
            ("taskHandover(", handover),
            ("consoleInstances:", console),
            ("workflowExecution(", execution),
            ("executeWorkflow(", execution),
            ("configuration:", console),
        ] {
            assert_eq!(sdl.contains(field), expected, "{profile:?} {field}");
        }
        assert!(sdl.contains("workflowDefinition("));
        assert!(sdl.contains("rerunSession("));
    }
    let app = Arc::new(HttpApplication::new(
        ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        build(HostSurfaceProfile::ServeBrowser),
        Arc::new(Sources),
        ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
    ));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(serve(
        listener,
        app,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let query = "{ consoleInstances { profile revision } }";
    let (_, anonymous) = post(address, "", query).await;
    assert_eq!(
        anonymous["errors"][0]["extensions"]["code"],
        "UNAUTHENTICATED"
    );
    let (status, authenticated) = post(address, "Authorization: Bearer read\r\n", query).await;
    assert_eq!(status, 200);
    assert_eq!(
        authenticated["data"]["consoleInstances"]["profile"],
        "fixture"
    );
    let (_, _) = post(
        address,
        "Authorization: Bearer read\r\n",
        "{ workflowDefinition(workflowName: \"x\") { revision } }",
    )
    .await;
    assert_eq!(authority.0.lock().unwrap().as_slice(), ["fixture"]);
    let (status, _) = post(address, "Authorization: Bearer read\r\n", "query A { consoleInstances { profile } } mutation B { removeProfileConfiguration(input: { profile: \"x\" }) { revision } }").await;
    assert_eq!(status, 403);
    let (status, response) = post(
        address,
        "Authorization: Bearer read\r\n",
        "{ taskHandover(taskId: \"task\") { errors { code } } }",
    )
    .await;
    assert_eq!(status, 200);
    assert_eq!(
        response["data"]["taskHandover"]["errors"][0]["code"],
        "not_found"
    );
    assert_eq!(handover.1.lock().unwrap()[0].id, "fixture");
    let report = "mutation Report($input: ReportAttemptInput!) { reportAttempt(input: $input) { errors { code } } }";
    let input = json!({"attemptId":"attempt", "token":"synthetic", "snapshot":{"text":"x".repeat(2_100_000)}, "deliverables":[]});
    let (status, response) = post_json(
        address,
        "Authorization: Bearer operate\r\n",
        json!({"query": report, "variables": {"input": input}}),
    )
    .await;
    assert_eq!(status, 200, "{response}");
    assert_eq!(handover.0.load(Ordering::SeqCst), 1);
    assert_eq!(handover.1.lock().unwrap()[1].id, "fixture");
    let mixed = "mutation Report($input: ReportAttemptInput!) { reportAttempt(input: $input) { errors { code } } deleteMutableWorkflow(input: {target: {workflowId: \"x\"}}) { accepted } }";
    let (status, _) = post_json(
        address,
        "Authorization: Bearer operate\r\n",
        json!({"query": mixed, "variables": {"input": input}}),
    )
    .await;
    assert_eq!(status, 413);
    let unselected = format!("query A {{ consoleInstances {{ profile }} }} {report}");
    let (status, _) = post_json(
        address,
        "Authorization: Bearer operate\r\n",
        json!({"query": unselected, "operationName":"A", "variables": {"input": input}}),
    )
    .await;
    assert_eq!(status, 413);
    assert_eq!(handover.0.load(Ordering::SeqCst), 1);
    stop.cancel();
    server.await.unwrap().unwrap();
}

async fn post(address: std::net::SocketAddr, auth: &str, query: &str) -> (u16, Value) {
    let body = if query.starts_with("query A ") {
        json!({"query":query,"operationName":"A"})
    } else {
        json!({"query":query})
    };
    post_json(address, auth, body).await
}
async fn post_json(address: std::net::SocketAddr, auth: &str, body: Value) -> (u16, Value) {
    let body = body.to_string();
    let request = format!(
        "POST /graphql HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\n{auth}Content-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let mut socket = TcpStream::connect(address).await.unwrap();
    socket.write_all(request.as_bytes()).await.unwrap();
    let mut response = Vec::new();
    socket.read_to_end(&mut response).await.unwrap();
    let response = String::from_utf8(response).unwrap();
    (
        response.split_whitespace().nth(1).unwrap().parse().unwrap(),
        serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap(),
    )
}
