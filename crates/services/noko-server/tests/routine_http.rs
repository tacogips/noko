#![cfg(unix)]
use async_graphql::{Request, async_trait::async_trait};
use http::HeaderMap;
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile, Scope,
    plugin::{Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider},
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
    routine::{RoutinePrincipal, RoutineProvider},
};
use noko_plugin::invocation::{InvocationId, PluginInvocationRegistry};
use noko_server::{
    AuthenticatedPrincipal, ConnectionLimits, HttpApplication, PluginAuthentication,
    PrincipalSources, ServerAdmission, ServerIdentity, serve,
};
use noko_store_sqlite::{SqliteStore, routine, schema};
use serde_json::{Value, json};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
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
    async fn client_token(&self, token: &str) -> Option<AuthenticatedPrincipal> {
        let scope = match token {
            "operate" | "foreign" => Scope::Operate,
            "read" => Scope::Read,
            _ => return None,
        };
        Some(AuthenticatedPrincipal {
            id: if token == "foreign" {
                "foreign"
            } else {
                "fixture"
            }
            .into(),
            scope,
            authoring: false,
        })
    }
    async fn browser_session(&self, _: &HeaderMap) -> Option<AuthenticatedPrincipal> {
        Some(AuthenticatedPrincipal {
            id: "browser".into(),
            scope: Scope::Operate,
            authoring: false,
        })
    }
}

const CREATE: &str = r#"createRoutine(input:{name:"Fixture",task:"Fixture task",every:"1h",workflowName:"fixture/workflow"}) { accepted routine { routineId } errors { code message } }"#;

#[tokio::test]
async fn routine_profiles_and_loopback_admission() {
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
    for (profile, present) in [
        (HostSurfaceProfile::ServeMachine, true),
        (HostSurfaceProfile::ServeBrowser, false),
        (HostSurfaceProfile::CliLibrary, true),
        (HostSurfaceProfile::NokoApp, true),
    ] {
        let schema = GraphqlSchema::with_routines(
            profile,
            registry.clone(),
            plugins.clone(),
            routines.clone(),
            false,
        );
        for field in [
            "routines(",
            "routine(",
            "createRoutine(",
            "completeRoutine(",
            "setRoutineStatus(",
            "setRoutineOverlapPolicy(",
            "deleteRoutine(",
        ] {
            assert_eq!(
                schema.sdl().contains(field),
                present,
                "{profile:?}: {field}"
            );
        }
        let response = schema
            .execute_as_routine(
                0,
                Request::new("{ query: __type(name: \"Query\") { fields { name } } mutation: __type(name: \"Mutation\") { fields { name } } }"),
                Scope::Read,
                RegistryPrincipal {
                    id: "fixture".into(),
                    locally_trusted: false,
                    authoring: false,
                },
                PluginPrincipal::Host,
                RoutinePrincipal {
                    scope: Scope::Read,
                    machine: false,
                    authenticated: true,
                },
            )
            .await
            .unwrap();
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        let introspection = response.data.into_json().unwrap().to_string();
        for field in [
            "routines",
            "routine",
            "createRoutine",
            "completeRoutine",
            "setRoutineStatus",
            "setRoutineOverlapPolicy",
            "deleteRoutine",
        ] {
            assert_eq!(
                introspection.contains(&format!("\"{field}\"")),
                present,
                "{profile:?}: {field}"
            );
        }
        if !present {
            let denied = schema
                .execute_as_routine(
                    0,
                    Request::new("{ routines { errors { code } } }"),
                    Scope::Read,
                    RegistryPrincipal {
                        id: "fixture".into(),
                        locally_trusted: false,
                        authoring: false,
                    },
                    PluginPrincipal::Host,
                    RoutinePrincipal {
                        scope: Scope::Read,
                        machine: false,
                        authenticated: true,
                    },
                )
                .await;
            assert!(matches!(
                denied,
                Err(noko_graphql::GraphqlError::ScopeInsufficient)
            ));
        }
    }
    let graph = Arc::new(GraphqlSchema::with_routines(
        HostSurfaceProfile::ServeMachine,
        registry.clone(),
        plugins.clone(),
        routines,
        true,
    ));
    let app = Arc::new(HttpApplication::new(
        ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        graph,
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
    async fn post(address: std::net::SocketAddr, token: Option<&str>, body: Value) -> (u16, Value) {
        let body = body.to_string();
        let auth = match token {
            Some("browser") => {
                "Origin: http://localhost\r\nX-Noko-CSRF: csrf\r\nCookie: session=fixture\r\n"
                    .to_owned()
            }
            Some(token) => format!("Authorization: Bearer {token}\r\n"),
            None => String::new(),
        };
        let request = format!(
            "POST /graphql HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\n{auth}Content-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let mut socket = TcpStream::connect(address).await.unwrap();
        socket.write_all(request.as_bytes()).await.unwrap();
        let mut response = Vec::new();
        socket.read_to_end(&mut response).await.unwrap();
        let response = String::from_utf8(response).unwrap();
        let status = response.split_whitespace().nth(1).unwrap().parse().unwrap();
        let body = response.split_once("\r\n\r\n").unwrap().1;
        (status, serde_json::from_str(body).unwrap())
    }
    let document = format!("mutation {{ {CREATE} }}");
    let (status, _) = post(address, Some("read"), json!({"query":document})).await;
    assert_eq!(status, 403);
    let (_, anonymous) = post(address, None, json!({"query":document})).await;
    assert_eq!(
        anonymous["errors"][0]["extensions"]["code"],
        "UNAUTHENTICATED"
    );
    let (_, browser) = post(address, Some("browser"), json!({"query":document})).await;
    assert_eq!(
        browser["errors"][0]["extensions"]["code"],
        "UNAUTHENTICATED"
    );
    let (_, unavailable) = post(
        address,
        Some("read"),
        json!({"query":"query { routines { errors { code } } }"}),
    )
    .await;
    assert_eq!(
        unavailable["errors"][0]["extensions"]["code"],
        "ROUTINE_UNAVAILABLE"
    );
    let mixed = format!(
        "mutation A {{ {CREATE} }} mutation B {{ deleteRoutine(input:{{routineId:\"missing\"}}) {{ accepted }} }}"
    );
    let (_, denied) = post(
        address,
        Some("operate"),
        json!({"query":mixed,"operationName":"A"}),
    )
    .await;
    assert_eq!(
        denied["errors"][0]["extensions"]["code"],
        "ROUTINE_UNAVAILABLE"
    );
    let unrelated = "query A { workflows { workflows { workflowId } } plugins { id } } mutation B { deleteRoutine(input:{routineId:\"missing\"}) { accepted } }";
    let (_, denied) = post(
        address,
        Some("operate"),
        json!({"query":unrelated,"operationName":"A"}),
    )
    .await;
    assert_eq!(
        denied["errors"][0]["extensions"]["code"],
        "ROUTINE_UNAVAILABLE"
    );
    assert!(registry.seen.lock().unwrap().is_none());
    assert_eq!(plugins.calls.load(Ordering::Relaxed), 0);
    let count: i64 = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM routines", [], |row| row.get(0))
                .unwrap())
        })
        .unwrap();
    assert_eq!(count, 0);
    assert!(!root.join("events").exists());
    let mixed = format!(
        "mutation {{ {CREATE} deleteRoutine(input:{{routineId:\"missing\"}}) {{ accepted }} }}"
    );
    let (_, denied) = post(address, Some("operate"), json!({"query":mixed})).await;
    assert_eq!(
        denied["errors"][0]["extensions"]["code"],
        "ROUTINE_UNAVAILABLE"
    );
    let fragments = format!(
        "mutation A {{ {CREATE} }} mutation B {{ ...Denied }} fragment Denied on Mutation {{ deleteRoutine(input:{{routineId:\"missing\"}}) {{ accepted }} }}"
    );
    let (_, denied) = post(
        address,
        Some("operate"),
        json!({"query":fragments,"operationName":"A"}),
    )
    .await;
    assert_eq!(
        denied["errors"][0]["extensions"]["code"],
        "ROUTINE_UNAVAILABLE"
    );
    let (_, invalid) = post(address, Some("operate"), json!({"query":"mutation { createRoutine(input:{name:\"Fixture\",task:\"task\",every:\"1h\",workflowName:\"fixture/workflow\",eventRoot:\"/tmp\"}) { accepted } }"})).await;
    assert_eq!(
        invalid["errors"][0]["extensions"]["code"],
        "INVALID_ROUTINE"
    );
    assert_eq!(
        invalid["errors"][0]["message"],
        "Remote routines use server-managed stores"
    );
    let (_, invalid) = post(address, Some("operate"), json!({"query":"mutation($input: CreateRoutineInput!) { createRoutine(input:$input) { accepted } }", "variables":{"input":{"name":"Fixture","task":"task","every":"1h","workflowName":"fixture/workflow","routineStoreRoot":"/tmp"}}})).await;
    assert_eq!(
        invalid["errors"][0]["extensions"]["code"],
        "INVALID_ROUTINE"
    );
    assert!(!root.join("events").exists());
    let count: i64 = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM routines", [], |row| row.get(0))
                .unwrap())
        })
        .unwrap();
    assert_eq!(count, 0);
    let (status, created) = post(address, Some("operate"), json!({"query":document})).await;
    assert_eq!(status, 200, "{created}");
    assert_eq!(
        created["data"]["createRoutine"]["accepted"], true,
        "{created}"
    );
    let id = created["data"]["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap();
    assert!(
        store
            .transaction(|tx| routine::get(tx, id))
            .unwrap()
            .is_some()
    );
    stop.cancel();
    tokio::time::timeout(Duration::from_secs(5), server)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}

#[tokio::test]
async fn authenticated_routine_owner_can_complete_over_http() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let registry_path = root.join("temporary-workflows");
    for path in [
        root.join("project"),
        registry_path.clone(),
        registry_path.join(".registry-state"),
        registry_path.join(".registry-state/locks"),
        registry_path.join(".registry-state/transactions"),
        registry_path.join("flow"),
    ] {
        std::fs::create_dir_all(&path).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(
        registry_path.join("flow/workflow.json"),
        br#"{"id":"flow","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    let registry = noko_registry::mutable::MutableRegistry::new(registry_path, root.clone());
    let catalog = Arc::new(noko_registry::catalog::Catalog::new(
        root.join("project"),
        root.clone(),
        registry.clone(),
    ));
    let service = Arc::new(
        noko_registry::service::RegistryService::with_shared_catalog(registry, catalog.clone()),
    );
    let activator = noko_server::builtin_execution::host_routine_activator(
        service,
        catalog.clone(),
        noko_server::builtin_execution::HostRoutineAuthority::AuthenticatedOwner,
    );
    let provider = Arc::new(RoutineProvider::new(
        store.clone(),
        root.join("events"),
        root.to_str().unwrap().into(),
        Some(activator),
        None,
    ));
    let graph = Arc::new(GraphqlSchema::with_routines(
        HostSurfaceProfile::NokoApp,
        Arc::new(Registry::default()),
        Arc::new(GraphPlugin::default()),
        provider,
        false,
    ));
    let app = Arc::new(HttpApplication::new(
        ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: None,
        },
        graph,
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
    async fn post(address: std::net::SocketAddr, token: &str, query: &str) -> Value {
        let body = json!({"query": query}).to_string();
        let request = format!(
            "POST /graphql HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nAuthorization: Bearer {token}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let mut socket = TcpStream::connect(address).await.unwrap();
        socket.write_all(request.as_bytes()).await.unwrap();
        let mut bytes = Vec::new();
        socket.read_to_end(&mut bytes).await.unwrap();
        let response = String::from_utf8(bytes).unwrap();
        serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
    }
    let created = post(address, "operate", r#"mutation { createRoutine(input: {name: "Owned", task: "Task", every: "1h", workflowName: "flow", deactivateWorkflowOnCompletion: true}) { routine { routineId } } }"#).await;
    let id = created["data"]["createRoutine"]["routine"]["routineId"]
        .as_str()
        .unwrap_or_else(|| panic!("{created}"));
    let query = format!(
        "mutation {{ completeRoutine(input: {{routineId: \"{id}\"}}) {{ accepted diagnostics }} }}"
    );
    let denied = post(address, "foreign", &query).await;
    assert_eq!(
        denied["errors"][0]["extensions"]["code"], "INVALID_ROUTINE",
        "{denied}"
    );
    let active_query = noko_registry::catalog::WorkflowQuery {
        scope: noko_registry::catalog::WorkflowScope::User,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: true,
    };
    assert!(catalog.resolve(&active_query).unwrap().candidate.active);
    assert_eq!(
        serde_json::to_value(
            store
                .transaction(|tx| routine::get(tx, id))
                .unwrap()
                .unwrap()
        )
        .unwrap()["status"],
        "active"
    );
    let allowed = post(address, "operate", &query).await;
    assert_eq!(
        allowed["data"]["completeRoutine"]["accepted"], true,
        "{allowed}"
    );
    assert!(
        allowed["data"]["completeRoutine"]["diagnostics"]
            .to_string()
            .contains("deactivated")
    );
    let query = noko_registry::catalog::WorkflowQuery {
        scope: noko_registry::catalog::WorkflowScope::User,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: true,
    };
    assert!(!catalog.resolve(&query).unwrap().candidate.active);
    stop.cancel();
    server.await.unwrap().unwrap();
}
