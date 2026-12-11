#![cfg(unix)]

#[path = "production_principals/credential_failures.rs"]
mod credential_failures;
#[path = "production_principals/plugin_isolation.rs"]
mod plugin_isolation;

use std::{
    io,
    net::{Ipv4Addr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use chrono::{DateTime, Utc};
use noko_clock::{Clock, FakeClock};
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile, Scope,
    plugin::{Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider},
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
};
use noko_plugin::{
    auth::PluginAuthorizationError,
    invocation::{
        InvocationEntry, InvocationId, InvocationLease, InvocationRegistration, ManifestEntry,
        PluginInvocationRegistry, ScopeSet,
    },
    manifest::{PluginId, PluginManifest},
};
use noko_server::{
    AdditionalRequest, AdditionalRoutes, BROWSER_SESSION_COOKIE, BrowserSessionPolicy,
    ConnectionLimits, HostPrincipalSources, HttpApplication, RequestMethod, ServerAdmission,
    ServerIdentity,
    api_keys::{ApiKeyIssue, ApiKeyStore, IssuedApiKey, KeyPurpose},
    passkeys::PasskeyService,
    plugin_ingress::{
        AuthorizedPluginRequest, PluginDispatchRequest, PluginRouteOperation, PluginRoutes,
        ScopedPluginOperation, dispatch_plugin_request,
    },
    serve,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

const GRAPHQL: &str = r#"{"query":"{ workflows { workflows { workflowId } } }"}"#;
const HOST: &str = "localhost";
const ORIGIN: &str = "http://localhost";
const WAIT: Duration = Duration::from_secs(5);
const SCOPED: &str = "/api/v1/plugin/fixture-operation/fixture";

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
struct HostRoutes {
    calls: AtomicUsize,
}

#[async_trait]
impl AdditionalRoutes for HostRoutes {
    async fn handle(&self, _: AdditionalRequest<'_>) -> Option<Response> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        Some(Response::new(Body::from("fixture additional route")))
    }
}

struct ScopedRoutes {
    registry: PluginInvocationRegistry,
    revoke_on_classification: Mutex<Option<InvocationId>>,
    classifications: AtomicUsize,
    calls: AtomicUsize,
}

#[async_trait]
impl PluginRoutes for ScopedRoutes {
    fn classify(&self, method: &RequestMethod, path: &[String]) -> Option<PluginRouteOperation> {
        self.classifications.fetch_add(1, Ordering::Relaxed);
        if path.get(3).is_some_and(|name| name == "mapped-owner") {
            return Some(PluginRouteOperation::OwnerControl);
        }
        let [_, _, _, operation, target] = path else {
            return None;
        };
        if operation != "fixture-operation" || *method != RequestMethod::Post {
            return None;
        }
        if let Some(victim) = self.revoke_on_classification.lock().unwrap().take() {
            self.registry.revoke(victim);
        }
        Some(PluginRouteOperation::Scoped(ScopedPluginOperation {
            required_scope: "kv:read".to_owned(),
            target: Some(PluginId::parse(target).ok()?),
        }))
    }

    async fn handle(&self, authorized: AuthorizedPluginRequest<'_>) -> Response {
        assert_eq!(authorized.context.plugin_id().as_str(), "fixture");
        assert!(authorized.context.effective_scopes().contains("kv:read"));
        assert_eq!(authorized.operation.target.unwrap().as_str(), "fixture");
        assert!(authorized.request.body.as_ref() == b"{}");
        self.calls.fetch_add(1, Ordering::Relaxed);
        Response::new(Body::from("scoped fixture response"))
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    addr: SocketAddr,
    stop: CancellationToken,
    serve: JoinHandle<io::Result<()>>,
    clock: Arc<FakeClock>,
    monotonic: Arc<Mutex<Instant>>,
    invocations: PluginInvocationRegistry,
    principals: Arc<HostPrincipalSources>,
    keys: Arc<ApiKeyStore>,
    passkeys: Arc<PasskeyService>,
    graph: Arc<Registry>,
    graph_plugin: Arc<GraphPlugin>,
    additional: Arc<HostRoutes>,
    plugins: Arc<ScopedRoutes>,
}

impl Fixture {
    async fn start() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
        let passkeys = Arc::new(PasskeyService::new(&home, ORIGIN).unwrap());
        let clock = Arc::new(FakeClock::new("2025-01-02T03:04:05Z".parse().unwrap()));
        let monotonic = Arc::new(Mutex::new(Instant::now()));
        let invocations = PluginInvocationRegistry::new();
        let principals = Arc::new(
            HostPrincipalSources::new(invocations.clone(), keys.clone(), clock.clone(), {
                let monotonic = monotonic.clone();
                move || *monotonic.lock().unwrap()
            })
            .with_browser(
                passkeys.clone(),
                BrowserSessionPolicy {
                    scope: Scope::Read,
                    authoring: true,
                },
            ),
        );
        let graph = Arc::new(Registry::default());
        let additional = Arc::new(HostRoutes::default());
        let plugins = Arc::new(ScopedRoutes {
            registry: invocations.clone(),
            revoke_on_classification: Mutex::new(None),
            classifications: AtomicUsize::new(0),
            calls: AtomicUsize::new(0),
        });
        let graph_plugin = Arc::new(GraphPlugin::default());
        let schema = Arc::new(GraphqlSchema::with_plugins(
            HostSurfaceProfile::ServeMachine,
            graph.clone(),
            graph_plugin.clone(),
        ));
        let app = Arc::new(
            HttpApplication::new(
                ServerAdmission {
                    authority: HOST.to_owned(),
                    origin: ORIGIN.to_owned(),
                    csrf_token: b"fixture-csrf".to_vec(),
                    anonymous_scope: Some(Scope::Read),
                },
                schema,
                principals.clone(),
                ServerIdentity::new(
                    uuid::Uuid::parse_str("8a196e18-5cdc-4f8c-9a61-aac750daa063").unwrap(),
                    "Fixture",
                )
                .unwrap(),
            )
            .with_additional_routes(additional.clone())
            .with_plugin_routes(plugins.clone()),
        );
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let stop = CancellationToken::new();
        let serve = tokio::spawn(serve(
            listener,
            app,
            ConnectionLimits::default(),
            stop.clone(),
        ));
        Self {
            _temp: temp,
            addr,
            stop,
            serve,
            clock,
            monotonic,
            invocations,
            principals,
            keys,
            passkeys,
            graph,
            graph_plugin,
            additional,
            plugins,
        }
    }

    fn issue_client(&self, purpose: KeyPurpose, expires_at: Option<DateTime<Utc>>) -> IssuedApiKey {
        self.keys
            .issue(
                ApiKeyIssue {
                    name: "Invented client fixture".to_owned(),
                    purpose,
                    worker_id: (purpose == KeyPurpose::Worker).then(|| "fixture-worker".to_owned()),
                    scope: Scope::Read,
                    expires_at,
                },
                self.clock.now(),
            )
            .unwrap()
    }

    fn issue_plugin(&self, authorized: bool, lifetime: Duration) -> InvocationLease {
        let ceiling = if authorized {
            ScopeSet::new(["kv:read", "owner:control", "plugin:read", "plugin:run"]).unwrap()
        } else {
            ScopeSet::default()
        };
        self.issue_plugin_with_scopes(ceiling, lifetime)
    }

    fn issue_plugin_with_scopes(&self, ceiling: ScopeSet, lifetime: Duration) -> InvocationLease {
        let manifest = PluginManifest::parse(
            r#"
id = "fixture"
name = "Invented plugin"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
host_scopes = ["kv:read", "owner:control", "plugin:read", "plugin:run"]
"#,
        )
        .unwrap();
        let now = *self.monotonic.lock().unwrap();
        self.invocations
            .issue(
                InvocationRegistration {
                    entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("run"))
                        .unwrap(),
                    workflow_session_id: None,
                    caller_ceiling: ceiling,
                    confinement_established: true,
                    expires_at: now + lifetime,
                },
                now,
            )
            .unwrap()
    }

    async fn post(
        &self,
        path: &str,
        bearer: Option<&str>,
        browser: Option<&str>,
        body: &str,
    ) -> (u16, String) {
        self.request("POST", path, bearer, browser, body).await
    }

    async fn request(
        &self,
        method: &str,
        path: &str,
        bearer: Option<&str>,
        browser: Option<&str>,
        body: &str,
    ) -> (u16, String) {
        let mut request = Zeroizing::new(format!(
            "{method} {path} HTTP/1.1\r\nHost: {HOST}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n",
            body.len()
        ));
        if let Some(bearer) = bearer {
            request.push_str("Authorization: Bearer ");
            request.push_str(bearer);
            request.push_str("\r\n");
        }
        if let Some(token) = browser {
            request.push_str("Origin: http://localhost\r\nX-Noko-CSRF: fixture-csrf\r\nCookie: ");
            request.push_str(BROWSER_SESSION_COOKIE);
            request.push('=');
            request.push_str(token);
            request.push_str("\r\n");
        }
        request.push_str("\r\n");
        request.push_str(body);
        tokio::time::timeout(WAIT, async {
            let mut socket = TcpStream::connect(self.addr).await.unwrap();
            socket.write_all(request.as_bytes()).await.unwrap();
            let mut response = Vec::new();
            socket.read_to_end(&mut response).await.unwrap();
            let response = String::from_utf8(response).unwrap();
            let status = response.split_whitespace().nth(1).unwrap().parse().unwrap();
            (status, response)
        })
        .await
        .unwrap()
    }

    async fn finish(self) {
        self.stop.cancel();
        tokio::time::timeout(WAIT, self.serve)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn loopback_probe_authenticates_read_only_and_requires_bearer() {
    let fixture = Fixture::start().await;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let addr = listener.local_addr().unwrap();
    let authority = format!("127.0.0.1:{}", addr.port());
    let app = Arc::new(
        HttpApplication::new(
            ServerAdmission {
                authority: format!("0.0.0.0:{}", addr.port()),
                origin: "http://0.0.0.0".into(),
                csrf_token: vec![],
                anonymous_scope: None,
            },
            Arc::new(GraphqlSchema::new(
                HostSurfaceProfile::ServeMachine,
                fixture.graph.clone(),
            )),
            fixture.principals.clone(),
            ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
        )
        .with_loopback_alias(authority.clone(), format!("http://{authority}"))
        .with_loopback_probe_token(Zeroizing::new("probe-fixture".into())),
    );
    let stop = CancellationToken::new();
    let task = tokio::spawn(serve(
        listener,
        app,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    for (host, bearer, expected) in [
        (authority.as_str(), Some("probe-fixture"), 200),
        (authority.as_str(), None, 401),
        ("foreign.invalid", Some("probe-fixture"), 403),
    ] {
        let authorization = bearer.map_or(String::new(), |token| {
            format!("Authorization: Bearer {token}\r\n")
        });
        let request = format!(
            "POST /graphql HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n{authorization}\r\n{GRAPHQL}",
            GRAPHQL.len()
        );
        let mut socket = TcpStream::connect(addr).await.unwrap();
        socket.write_all(request.as_bytes()).await.unwrap();
        let mut response = Vec::new();
        socket.read_to_end(&mut response).await.unwrap();
        let response = String::from_utf8(response).unwrap();
        assert_eq!(
            response
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse::<u16>()
                .unwrap(),
            expected
        );
    }
    let principal = fixture.graph.seen.lock().unwrap().clone().unwrap();
    assert_eq!(principal.id, "local-probe");
    assert!(!principal.locally_trusted);
    stop.cancel();
    task.await.unwrap().unwrap();
    fixture.finish().await;
}

#[tokio::test]
async fn plugin_graphql_scope_and_all_operations_are_checked_over_http() {
    let fixture = Fixture::start().await;
    let active = fixture.issue_plugin(true, Duration::from_secs(30));
    let missing = fixture.issue_plugin(false, Duration::from_secs(30));
    let token = active.token().expose_secret();
    let read = r#"{"query":"{ plugin(id:\"fixture\") { id } }"}"#;
    let run = r#"{"query":"mutation { runPluginAction(id:\"fixture\",action:\"run\",workflow:\"noko/run\") { accepted } }"}"#;
    let (status, response) = fixture.post("/graphql", Some(token), None, read).await;
    assert_eq!(status, 200);
    assert!(response.contains("fixture"));
    let (status, response) = fixture.post("/graphql", Some(token), None, run).await;
    assert_eq!(status, 200);
    assert!(response.contains("\"accepted\":true"));
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 2);
    let read_only = fixture.issue_plugin_with_scopes(
        ScopeSet::new(["plugin:read"]).unwrap(),
        Duration::from_secs(30),
    );
    let run_only = fixture.issue_plugin_with_scopes(
        ScopeSet::new(["plugin:run"]).unwrap(),
        Duration::from_secs(30),
    );
    let (status, response) = fixture
        .post(
            "/graphql",
            Some(read_only.token().expose_secret()),
            None,
            read,
        )
        .await;
    assert_eq!(status, 200);
    assert!(response.contains("fixture"));
    let before = fixture.graph_plugin.calls.load(Ordering::Relaxed);
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some(read_only.token().expose_secret()),
                None,
                run
            )
            .await
            .0,
        403
    );
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), before);
    let before = fixture.graph_plugin.calls.load(Ordering::Relaxed);
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some(run_only.token().expose_secret()),
                None,
                read
            )
            .await
            .0,
        403
    );
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), before);
    let (status, response) = fixture
        .post(
            "/graphql",
            Some(run_only.token().expose_secret()),
            None,
            run,
        )
        .await;
    assert_eq!(status, 200);
    assert!(response.contains("\"accepted\":true"));
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 4);
    let denied = [
        r#"{"query":"{ plugin(id:\"other\") { id } }"}"#,
        r#"{"query":"{ plugins { id } }"}"#,
        r#"{"query":"{ __schema { queryType { name } } }"}"#,
        r#"{"query":"{ plugin(id:\"fixture\") { __typename } }"}"#,
        r#"{"query":"query Read { plugin(id:\"fixture\") { ...Info } } fragment Info on Plugin { __typename }"}"#,
        r#"{"query":"mutation A { runPluginAction(id:\"fixture\",action:\"run\",workflow:\"noko/run\") { accepted } } mutation B { disablePlugin(id:\"fixture\") { accepted } }","operationName":"A"}"#,
    ];
    for body in denied {
        assert_eq!(
            fixture.post("/graphql", Some(token), None, body).await.0,
            403
        );
    }
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some(missing.token().expose_secret()),
                None,
                read
            )
            .await
            .0,
        403
    );
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 4);
    let finishing = fixture.issue_plugin(true, Duration::from_secs(30));
    *fixture.graph_plugin.revoke_on_run.lock().unwrap() =
        Some((fixture.invocations.clone(), finishing.invocation_id()));
    let (status, response) = fixture
        .post(
            "/graphql",
            Some(finishing.token().expose_secret()),
            None,
            run,
        )
        .await;
    assert_eq!(status, 200);
    assert!(response.contains("\"accepted\":true"));
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 5);
    let race = fixture.issue_plugin(true, Duration::from_secs(30));
    *fixture.graph_plugin.revoke_on_run.lock().unwrap() =
        Some((fixture.invocations.clone(), race.invocation_id()));
    let two_runs = r#"{"query":"mutation { first: runPluginAction(id:\"fixture\",action:\"run\",workflow:\"noko/run\") { accepted } second: runPluginAction(id:\"fixture\",action:\"run\",workflow:\"noko/run\") { accepted } }"}"#;
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some(race.token().expose_secret()),
                None,
                two_runs
            )
            .await
            .0,
        401
    );
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 6);
    fixture.invocations.revoke(active.invocation_id());
    assert_eq!(
        fixture.post("/graphql", Some(token), None, read).await.0,
        401
    );
    let expired = fixture.issue_plugin(true, Duration::from_secs(1));
    *fixture.monotonic.lock().unwrap() += Duration::from_secs(1);
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some(expired.token().expose_secret()),
                None,
                read
            )
            .await
            .0,
        401
    );
    assert_eq!(fixture.graph_plugin.calls.load(Ordering::Relaxed), 6);
    fixture.finish().await;
}

#[tokio::test]
async fn real_client_and_plugin_tokens_are_disjoint_over_loopback() {
    let fixture = Fixture::start().await;
    let client = fixture.issue_client(KeyPurpose::Client, None);
    let plugin = fixture.issue_plugin(true, Duration::from_secs(30));
    let token = plugin.token().expose_secret();

    let (status, response) = fixture.post(SCOPED, Some(token), None, "{}").await;
    assert_eq!(status, 200);
    assert!(response.contains("scoped fixture response") && !response.contains(token));
    assert!(
        response
            .to_ascii_lowercase()
            .contains("cache-control: no-store")
    );
    for owner in [
        "/graphql",
        "/api/v1/auth/logout",
        "/api/v1/plugin/%69nstall",
        "/api/v1/plugin/mapped-owner",
    ] {
        assert_eq!(fixture.post(owner, Some(token), None, GRAPHQL).await.0, 403);
    }
    assert_eq!(fixture.additional.calls.load(Ordering::Relaxed), 0);
    assert_eq!(fixture.plugins.calls.load(Ordering::Relaxed), 1);

    assert_eq!(
        fixture
            .post("/graphql", Some(&client.token), None, GRAPHQL)
            .await
            .0,
        200
    );
    let recorded = fixture.graph.seen.lock().unwrap().clone().unwrap();
    assert_eq!(recorded.id, client.record.id);
    assert!(!recorded.authoring && !recorded.locally_trusted);
    assert_eq!(
        fixture
            .post(SCOPED, Some(&client.token), None, "{}")
            .await
            .0,
        403
    );
    assert_eq!(
        fixture
            .post("/graphql", Some("noko_plg_invalid"), None, GRAPHQL)
            .await
            .0,
        401
    );
    assert_eq!(
        fixture
            .post("/api/v1/auth/logout", Some("noko_plg_invalid"), None, "{}")
            .await
            .0,
        401
    );
    assert_eq!(fixture.post(SCOPED, None, None, "{}").await.0, 401);
    assert_eq!(fixture.additional.calls.load(Ordering::Relaxed), 0);
    fixture.finish().await;
}

#[tokio::test]
async fn exact_scope_target_expiry_revocation_and_live_dispatch_recheck() {
    let fixture = Fixture::start().await;
    let denied = fixture.issue_plugin(false, Duration::from_secs(30));
    let wrong = "/api/v1/plugin/fixture-operation/other";
    assert_eq!(
        fixture
            .post(SCOPED, Some(denied.token().expose_secret()), None, "{}")
            .await
            .0,
        403
    );
    let active = fixture.issue_plugin(true, Duration::from_secs(30));
    let token = active.token().expose_secret();
    assert_eq!(fixture.post(wrong, Some(token), None, "{}").await.0, 403);

    let future_socket = fixture
        .principals
        .plugin_ingress()
        .authenticate_socket(Some(token))
        .unwrap();
    assert!(matches!(
        fixture
            .principals
            .plugin_ingress()
            .authenticate_socket(Some("ordinary-fixture")),
        Err(PluginAuthorizationError::Unauthorized)
    ));
    let path = ["api", "v1", "plugin", "fixture-operation", "fixture"].map(str::to_owned);
    fn transport_request(components: &[String]) -> PluginDispatchRequest<'_> {
        PluginDispatchRequest {
            method: &RequestMethod::Post,
            components,
            body: bytes::Bytes::from_static(b"{}"),
            cancelled: CancellationToken::new(),
        }
    }
    let authorized = dispatch_plugin_request(
        future_socket.clone(),
        Some(fixture.plugins.as_ref()),
        transport_request(&path),
    )
    .await
    .unwrap();
    assert_eq!(authorized.status(), http::StatusCode::OK);
    let owner = ["api", "v1", "plugin", "install"].map(str::to_owned);
    let blocked = dispatch_plugin_request(
        future_socket.clone(),
        Some(fixture.plugins.as_ref()),
        transport_request(&owner),
    )
    .await;
    assert!(matches!(blocked, Err(error) if error.status == http::StatusCode::FORBIDDEN));
    *fixture.plugins.revoke_on_classification.lock().unwrap() = Some(active.invocation_id());
    assert_eq!(fixture.post(SCOPED, Some(token), None, "{}").await.0, 401);
    let dispatch = dispatch_plugin_request(
        future_socket,
        Some(fixture.plugins.as_ref()),
        PluginDispatchRequest {
            method: &RequestMethod::Post,
            components: &path,
            body: bytes::Bytes::from_static(b"{}"),
            cancelled: CancellationToken::new(),
        },
    )
    .await;
    assert!(matches!(dispatch, Err(error) if error.status == http::StatusCode::UNAUTHORIZED));

    let expiring = fixture.issue_plugin(true, Duration::from_secs(1));
    let expiring_client = fixture.issue_client(
        KeyPurpose::Client,
        Some(fixture.clock.now() + chrono::TimeDelta::seconds(1)),
    );
    *fixture.monotonic.lock().unwrap() += Duration::from_secs(1);
    fixture.clock.advance(Duration::from_secs(1));
    assert_eq!(
        fixture
            .post(SCOPED, Some(expiring.token().expose_secret()), None, "{}")
            .await
            .0,
        401
    );
    assert_eq!(
        fixture
            .post("/graphql", Some(&expiring_client.token), None, GRAPHQL)
            .await
            .0,
        401
    );
    let revoked_client = fixture.issue_client(KeyPurpose::Client, None);
    fixture
        .keys
        .revoke(&revoked_client.record.id, fixture.clock.now())
        .unwrap();
    assert_eq!(
        fixture
            .post("/graphql", Some(&revoked_client.token), None, GRAPHQL)
            .await
            .0,
        401
    );
    assert_eq!(fixture.plugins.calls.load(Ordering::Relaxed), 1);
    fixture.finish().await;
}

fn enroll_browser(fixture: &Fixture) -> noko_server::passkeys::PasskeySession {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use ciborium::Value as Cbor;
    use ring::{
        digest::{SHA256, digest},
        rand::SystemRandom,
        signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair},
    };

    let cbor = |value| {
        let mut bytes = Vec::new();
        ciborium::ser::into_writer(&value, &mut bytes).unwrap();
        bytes
    };
    let now = fixture.clock.now();
    let user = fixture.passkeys.provision_user("Browser fixture").unwrap();
    let challenge = fixture.passkeys.begin_registration(user.id, now).unwrap();
    let rng = SystemRandom::new();
    let secret = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
    let key =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, secret.as_ref(), &rng).unwrap();
    let public = key.public_key().as_ref();
    let cose = cbor(Cbor::Map(vec![
        (Cbor::from(1), Cbor::from(2)),
        (Cbor::from(3), Cbor::from(-7)),
        (Cbor::from(-1), Cbor::from(1)),
        (Cbor::from(-2), Cbor::Bytes(public[1..33].to_vec())),
        (Cbor::from(-3), Cbor::Bytes(public[33..65].to_vec())),
    ]));
    let id = b"offline-principal-fixture";
    let mut auth = digest(&SHA256, HOST.as_bytes()).as_ref().to_vec();
    auth.push(0x45);
    auth.extend(0u32.to_be_bytes());
    auth.extend([0; 16]);
    auth.extend(u16::try_from(id.len()).unwrap().to_be_bytes());
    auth.extend(id);
    auth.extend(cose);
    let attestation = cbor(Cbor::Map(vec![
        (Cbor::Text("fmt".into()), Cbor::Text("none".into())),
        (Cbor::Text("attStmt".into()), Cbor::Map(vec![])),
        (Cbor::Text("authData".into()), Cbor::Bytes(auth)),
    ]));
    let client_data = serde_json::to_vec(&serde_json::json!({
        "type": "webauthn.create",
        "challenge": URL_SAFE_NO_PAD.encode(challenge.response.public_key.challenge.as_slice()),
        "origin": ORIGIN,
        "crossOrigin": false,
    }))
    .unwrap();
    let credential = serde_json::from_value(serde_json::json!({
        "id": URL_SAFE_NO_PAD.encode(id),
        "rawId": URL_SAFE_NO_PAD.encode(id),
        "type": "public-key",
        "response": {
            "attestationObject": URL_SAFE_NO_PAD.encode(&attestation),
            "clientDataJSON": URL_SAFE_NO_PAD.encode(&client_data),
        },
    }))
    .unwrap();
    fixture
        .passkeys
        .finish_registration(&challenge.ceremony_id, &credential, now)
        .unwrap()
}

#[tokio::test]
async fn real_passkey_cookie_uses_browser_policy_and_respects_revocation() {
    let fixture = Fixture::start().await;
    let session = enroll_browser(&fixture);
    let (status, response) = fixture
        .post("/graphql", None, Some(&session.token), GRAPHQL)
        .await;
    assert_eq!(status, 200);
    assert!(!response.contains(session.token.as_str()));
    let recorded = fixture.graph.seen.lock().unwrap().clone().unwrap();
    assert_eq!(recorded.id, session.user_id.to_string());
    assert!(recorded.authoring && !recorded.locally_trusted);

    let mutation = r#"{"query":"mutation { deleteMutableWorkflow(input:{target:{workflowId:\"fixture\"}}){accepted} }"}"#;
    assert_eq!(
        fixture
            .post("/graphql", None, Some(&session.token), mutation)
            .await
            .0,
        403
    );
    assert_eq!(
        fixture
            .post(
                "/graphql",
                Some("noko_plg_unknown"),
                Some(&session.token),
                GRAPHQL
            )
            .await
            .0,
        401
    );
    fixture
        .passkeys
        .revoke_credential(&session.credential_id)
        .unwrap();
    assert_eq!(
        fixture
            .post("/graphql", None, Some(&session.token), GRAPHQL)
            .await
            .0,
        401
    );
    fixture.finish().await;
}
