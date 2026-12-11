//! Loopback tests of the actual HTTP/1 listener and GraphQL provider dispatch.

use async_graphql::async_trait::async_trait;
use http::{HeaderMap, header};
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile, Scope,
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
};
use noko_server::{
    AuthenticatedPrincipal, ConnectionLimits, HTTP_MAX_HEADER_BYTES, HttpApplication,
    PluginAuthentication, PrincipalSourceError, PrincipalSources, ServerAdmission, ServerIdentity,
    bind_address, serve,
};
use serde_json::{Value, json};
use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    sync::Notify,
    task::JoinHandle,
    time::timeout,
};
use tokio_util::sync::CancellationToken;

const SERVER_ID: &str = "8a196e18-5cdc-4f8c-9a61-aac750daa063";
const HOST: &str = "fixture.local";
const WAIT: Duration = Duration::from_secs(4);
const GRAPHQL_LIMIT: usize = 5 * 1024 * 1024;

#[derive(Default)]
struct Sources {
    client_calls: AtomicUsize,
    browser_calls: AtomicUsize,
}

#[async_trait]
impl PrincipalSources for Sources {
    async fn plugin_token(&self, bearer: &str) -> PluginAuthentication {
        match bearer {
            "active-fixture" => PluginAuthentication::Active,
            "revoked-fixture" => PluginAuthentication::Rejected,
            _ => PluginAuthentication::Unrecognized,
        }
    }

    async fn client_token(
        &self,
        bearer: &str,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        self.client_calls.fetch_add(1, Ordering::Relaxed);
        Ok((bearer == "read-fixture").then(|| AuthenticatedPrincipal {
            id: "client-fixture".into(),
            scope: Scope::Read,
            authoring: false,
        }))
    }

    async fn browser_session(
        &self,
        headers: &HeaderMap,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        self.browser_calls.fetch_add(1, Ordering::Relaxed);
        Ok((headers
            .get(header::COOKIE)
            .is_some_and(|value| value == "session=fixture"))
        .then(|| AuthenticatedPrincipal {
            id: "browser-fixture".into(),
            scope: Scope::Read,
            authoring: false,
        }))
    }
}

#[derive(Default)]
struct Registry {
    reads: AtomicUsize,
    entered_stall: Notify,
}

#[async_trait]
impl WorkflowRegistryProvider for Registry {
    async fn workflows(
        &self,
        principal: &RegistryPrincipal,
        filter: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
        assert!(!principal.locally_trusted);
        self.reads.fetch_add(1, Ordering::Relaxed);
        if filter.query.as_deref() == Some("wait") {
            self.entered_stall.notify_one();
            std::future::pending().await
        } else {
            Ok(vec![])
        }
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

struct Fixture {
    addr: SocketAddr,
    token: CancellationToken,
    server: JoinHandle<io::Result<()>>,
    sources: Arc<Sources>,
    registry: Arc<Registry>,
}

impl Fixture {
    async fn start(anonymous_scope: Option<Scope>, limits: ConnectionLimits) -> Self {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let addr = listener.local_addr().unwrap();
        let sources = Arc::new(Sources::default());
        let registry = Arc::new(Registry::default());
        let schema = Arc::new(GraphqlSchema::new(
            HostSurfaceProfile::ServeMachine,
            registry.clone(),
        ));
        let app = Arc::new(HttpApplication::new(
            ServerAdmission {
                authority: HOST.into(),
                origin: "http://fixture.local".into(),
                csrf_token: b"csrf-fixture".to_vec(),
                anonymous_scope,
            },
            schema,
            sources.clone(),
            ServerIdentity::new(uuid::Uuid::parse_str(SERVER_ID).unwrap(), "Fixture server")
                .unwrap(),
        ));
        let token = CancellationToken::new();
        let server = tokio::spawn(serve(listener, app, limits, token.clone()));
        Self {
            addr,
            token,
            server,
            sources,
            registry,
        }
    }

    async fn connect(&self) -> TcpStream {
        TcpStream::connect(self.addr).await.unwrap()
    }

    async fn call(&self, request: impl AsRef<[u8]>) -> WireResponse {
        let mut stream = self.connect().await;
        timeout(WAIT, stream.write_all(request.as_ref()))
            .await
            .unwrap()
            .unwrap();
        WireResponse::read(stream).await
    }

    async fn finish(self) {
        self.token.cancel();
        timeout(WAIT, self.server).await.unwrap().unwrap().unwrap();
    }
}

struct WireResponse {
    status: u16,
    head: String,
    body: String,
}

impl WireResponse {
    async fn read(stream: TcpStream) -> Self {
        let mut stream = BufReader::new(stream);
        timeout(WAIT, async {
            let mut head = String::new();
            loop {
                let count = stream.read_line(&mut head).await.unwrap();
                assert!(count != 0, "missing final HTTP response: {head:?}");
                if head.ends_with("\r\n\r\n") {
                    break;
                }
            }
            let status = head.split_whitespace().nth(1).unwrap().parse().unwrap();
            let head = head.to_ascii_lowercase();
            let length = head
                .lines()
                .find_map(|line| {
                    line.strip_prefix("content-length: ")
                        .and_then(|value| value.parse().ok())
                })
                .unwrap_or(0);
            let mut body = vec![0; length];
            stream.read_exact(&mut body).await.unwrap();
            Self {
                status,
                head,
                body: String::from_utf8(body).unwrap(),
            }
        })
        .await
        .unwrap()
    }

    fn hardened(&self) {
        for header in [
            "x-content-type-options: nosniff",
            "x-frame-options: deny",
            "referrer-policy: no-referrer",
        ] {
            assert!(
                self.head.contains(header),
                "missing {header} in {:?}",
                self.head
            );
        }
        if self.status >= 400 {
            assert!(self.head.contains("cache-control: no-store"));
        }
    }

    fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap()
    }

    fn expect_origin(&self) {
        assert!(
            self.head
                .contains(&format!("x-noko-server-id: {SERVER_ID}"))
        );
        assert_eq!(
            self.json()["extensions"]["origin"],
            json!({
                "serverId": SERVER_ID,
                "serverName": "Fixture server"
            })
        );
    }

    fn expect_no_origin(&self) {
        assert!(!self.head.contains("x-noko-server-id:"));
        assert!(
            self.json()
                .get("extensions")
                .and_then(|value| value.get("origin"))
                .is_none()
        );
    }

    fn payload_too_large(&self) {
        self.hardened();
        assert_eq!(self.status, 413);
        assert_eq!(
            self.json()["errors"][0]["extensions"]["code"],
            "PAYLOAD_TOO_LARGE"
        );
    }
}

fn post(body: &str, extra: &str) -> String {
    format!(
        "POST /graphql HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: Application/JSON ;charset=utf-8\r\nContent-Length: {}\r\n{extra}\r\n{body}",
        body.len()
    )
}
fn query() -> String {
    json!({"query":"{ workflows { workflows { workflowId } } }"}).to_string()
}

#[test]
fn only_ip_literals_and_localhost_are_bindable() {
    assert_eq!(
        bind_address("localhost", 8787).unwrap().ip(),
        IpAddr::V4(Ipv4Addr::LOCALHOST)
    );
    assert!(bind_address("::1", 8787).is_ok());
    assert!(bind_address("fixture.local", 8787).is_err());
    assert!(bind_address("127.0.0.1", 0).is_err());
}

#[cfg(unix)]
#[test]
fn identity_loads_only_from_the_private_host_file() {
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    let folder = tempfile::tempdir().unwrap();
    let root = folder.path().canonicalize().unwrap().join("nokoapp");
    noko_fsafe::ensure_private_dir(&root, &Default::default()).unwrap();
    assert!(ServerIdentity::load(&root).is_err());
    let identity = root.join("server-identity.json");
    let bytes = serde_json::to_vec(&json!({"serverId":SERVER_ID,"name":"Fixture server"})).unwrap();
    noko_fsafe::write_private(&identity, &bytes).unwrap();
    assert!(ServerIdentity::load(&root).is_ok());
    fs::set_permissions(&identity, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(ServerIdentity::load(&root).is_err());
    let renamed = root.join("renamed.json");
    fs::rename(&identity, &renamed).unwrap();
    fs::set_permissions(&renamed, fs::Permissions::from_mode(0o600)).unwrap();
    symlink(&renamed, &identity).unwrap();
    assert!(ServerIdentity::load(&root).is_err());
}

#[tokio::test]
async fn health_and_graphql_are_real_and_unmounted_routes_return_not_found() {
    let fixture = Fixture::start(None, ConnectionLimits::default()).await;
    let health = fixture
        .call(format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\n\r\n"))
        .await;
    assert_eq!(health.status, 200);
    health.hardened();
    assert_eq!(health.json(), json!({"serviceName":"noko"}));

    let auth = "Authorization: Bearer read-fixture\r\n";
    let graphql = fixture.call(post(&query(), auth)).await;
    graphql.hardened();
    assert_eq!(graphql.status, 200);
    graphql.expect_origin();
    assert_eq!(graphql.json()["data"]["workflows"]["workflows"], json!([]));
    assert_eq!(fixture.registry.reads.load(Ordering::Relaxed), 1);

    let body = json!({"query":"query View { workflows { workflows { name } } } mutation Other { deleteMutableWorkflow(input:{target:{workflowId:\"fixture\"}}){accepted} }","operationName":"View"}).to_string();
    let forbidden = fixture.call(post(&body, auth)).await;
    forbidden.hardened();
    assert_eq!(forbidden.status, 403);
    forbidden.expect_origin();
    assert_eq!(forbidden.json()["error"], "scope_insufficient");
    let invalid = fixture.call(post("{", auth)).await;
    assert_eq!(invalid.status, 400);
    invalid.expect_origin();
    assert_eq!(invalid.json()["error"], "invalid_graphql_request");
    let field_error = fixture
        .call(post(
            &json!({"query":"{ workflows { omittedField } }"}).to_string(),
            auth,
        ))
        .await;
    assert_eq!(field_error.status, 200);
    field_error.expect_origin();
    assert!(!field_error.json()["errors"].as_array().unwrap().is_empty());
    assert_eq!(fixture.registry.reads.load(Ordering::Relaxed), 1);

    for path in [
        "/overview",
        "/api/v1/auth/state",
        "/static/index.html",
        "/note",
        "/graphql/other",
    ] {
        let missing = fixture
            .call(format!("GET {path} HTTP/1.1\r\nHost: {HOST}\r\n\r\n"))
            .await;
        missing.hardened();
        assert_eq!(missing.status, 404);
    }
    fixture.finish().await;
}

#[tokio::test]
async fn unknown_api_route_returns_console_error_envelope() {
    let fixture = Fixture::start(None, ConnectionLimits::default()).await;
    for path in ["/api/v1/settings/workers", "/api/v1/auth/unknown"] {
        let response = fixture
            .call(format!("GET {path} HTTP/1.1\r\nHost: {HOST}\r\n\r\n"))
            .await;
        assert_eq!(response.status, 404);
        response.hardened();
        assert_eq!(
            response.json(),
            json!({"error":{"code":"not_found","message":"Unknown API route"},"revision":2})
        );
    }
    fixture.finish().await;
}

#[tokio::test]
async fn staged_authentication_does_not_grant_implicit_or_fallback_access() {
    let fixture = Fixture::start(None, ConnectionLimits::default()).await;
    let overlapping_token = format!("Authorization: Bearer noko_plg_{}\r\n", "A".repeat(39));
    for (token, expected) in [
        ("", 401),
        (overlapping_token.as_str(), 401),
        ("Authorization: Bearer revoked-fixture\r\n", 401),
        ("Authorization: Bearer active-fixture\r\n", 403),
    ] {
        let response = fixture.call(post(&query(), token)).await;
        response.hardened();
        assert_eq!(response.status, expected);
        if expected == 403 {
            response.expect_origin();
        } else {
            response.expect_no_origin();
        }
    }
    assert_eq!(fixture.sources.client_calls.load(Ordering::Relaxed), 0);
    assert_eq!(fixture.registry.reads.load(Ordering::Relaxed), 0);

    let cookie_only = fixture
        .call(post(&query(), "Cookie: session=fixture\r\n"))
        .await;
    assert_eq!(cookie_only.status, 401);
    let csrf = "Origin: http://fixture.local\r\nX-Noko-CSRF: csrf-fixture\r\n";
    let denied = fixture.call(post(&query(), csrf)).await;
    assert_eq!(denied.status, 401);
    let allowed = fixture
        .call(post(
            &query(),
            &format!("{csrf}Cookie: session=fixture\r\n"),
        ))
        .await;
    assert_eq!(allowed.status, 200);
    allowed.expect_origin();
    assert_eq!(fixture.sources.browser_calls.load(Ordering::Relaxed), 2);
    assert_eq!(fixture.registry.reads.load(Ordering::Relaxed), 1);
    fixture.finish().await;

    let guest = Fixture::start(Some(Scope::Read), ConnectionLimits::default()).await;
    let anonymous = guest.call(post(&query(), "")).await;
    assert_eq!(anonymous.status, 200);
    anonymous.expect_no_origin();
    let mutation = json!({"query":"mutation { deleteMutableWorkflow(input:{target:{workflowId:\"fixture\"}}){accepted} }"}).to_string();
    assert_eq!(guest.call(post(&mutation, "")).await.status, 403);
    guest.finish().await;
}

#[tokio::test]
async fn announced_streamed_and_selected_graphql_limits_emit_protocol_413() {
    let fixture = Fixture::start(Some(Scope::Read), ConnectionLimits::default()).await;
    let announced = fixture.call(format!("POST /graphql HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nExpect: 100-continue\r\n\r\n", GRAPHQL_LIMIT+1)).await;
    announced.payload_too_large();

    let mut stream = fixture.connect().await;
    let head = format!(
        "POST /graphql HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n",
        GRAPHQL_LIMIT + 1
    );
    timeout(WAIT, async {
        stream.write_all(head.as_bytes()).await.unwrap();
        stream
            .write_all(&vec![b' '; GRAPHQL_LIMIT + 1])
            .await
            .unwrap();
        let _ = stream.write_all(b"\r\n0\r\n\r\n").await;
    })
    .await
    .unwrap();
    WireResponse::read(stream).await.payload_too_large();

    let valid_oversize = json!({"query":"{ workflows { workflows { name } } }","extensions":{"fixture":"x".repeat(2*1024*1024)}}).to_string();
    fixture
        .call(post(&valid_oversize, ""))
        .await
        .payload_too_large();
    assert_eq!(fixture.registry.reads.load(Ordering::Relaxed), 0);
    fixture.finish().await;
}

#[tokio::test]
async fn expect_continue_releases_body_only_after_admission() {
    let fixture = Fixture::start(Some(Scope::Read), ConnectionLimits::default()).await;
    let payload = query();
    let mut stream = BufReader::new(fixture.connect().await);
    let head = format!(
        "POST /graphql HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nExpect: 100-continue\r\n\r\n",
        payload.len()
    );
    timeout(WAIT, async {
        stream.get_mut().write_all(head.as_bytes()).await.unwrap();
        let mut interim = String::new();
        stream.read_line(&mut interim).await.unwrap();
        stream.read_line(&mut interim).await.unwrap();
        assert_eq!(interim, "HTTP/1.1 100 Continue\r\n\r\n");
        stream
            .get_mut()
            .write_all(payload.as_bytes())
            .await
            .unwrap();
    })
    .await
    .unwrap();
    let response = WireResponse::read(stream.into_inner()).await;
    response.hardened();
    assert_eq!(response.status, 200);
    fixture.finish().await;
}

#[tokio::test]
async fn raw_header_bound_and_parser_rejections_are_hardened() {
    let fixture = Fixture::start(None, ConnectionLimits::default()).await;
    let head = format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\nX-Pad: ");
    let trailer = "\r\n\r\n";
    let padding = "a".repeat(HTTP_MAX_HEADER_BYTES - head.len() - trailer.len());
    let exact = fixture.call(format!("{head}{padding}{trailer}")).await;
    exact.hardened();
    assert_eq!(exact.status, 200);
    let over = fixture.call(format!("{head}{padding}x{trailer}")).await;
    over.hardened();
    assert_eq!(over.status, 431);

    for (wire, status) in [
        (
            format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\nHost: {HOST}\r\n\r\n"),
            403,
        ),
        (
            format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\nbad header\r\n\r\n"),
            400,
        ),
    ] {
        let result = fixture.call(wire).await;
        result.hardened();
        assert_eq!(result.status, status);
    }
    fixture.finish().await;
}

#[tokio::test]
async fn read_timeout_bounds_partial_headers_and_bodies() {
    let fixture = Fixture::start(
        Some(Scope::Read),
        ConnectionLimits {
            max_connections: 2,
            request_read_timeout: Duration::from_millis(100),
        },
    )
    .await;
    for partial in [
        format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\n"),
        format!(
            "POST /graphql HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{{"
        ),
    ] {
        let response = fixture.call(partial).await;
        response.hardened();
        assert_eq!(response.status, 408);
    }
    fixture.finish().await;
}

#[tokio::test]
async fn connection_capacity_and_graceful_cancellation_apply_to_pending_work() {
    let fixture = Fixture::start(
        Some(Scope::Read),
        ConnectionLimits {
            max_connections: 1,
            request_read_timeout: Duration::from_secs(3),
        },
    )
    .await;
    let body = json!({"query":"{ workflows(filter:{query:\"wait\"}) { workflows { name } } }"})
        .to_string();
    let mut active = fixture.connect().await;
    active
        .write_all(post(&body, "Authorization: Bearer read-fixture\r\n").as_bytes())
        .await
        .unwrap();
    timeout(WAIT, fixture.registry.entered_stall.notified())
        .await
        .unwrap();

    let mut queued = fixture.connect().await;
    queued
        .write_all(format!("GET /healthz HTTP/1.1\r\nHost: {HOST}\r\n\r\n").as_bytes())
        .await
        .unwrap();
    let mut first_byte = [0];
    assert!(
        timeout(Duration::from_millis(100), queued.read(&mut first_byte))
            .await
            .is_err()
    );

    fixture.token.cancel();
    let response = WireResponse::read(active).await;
    response.hardened();
    assert_eq!(response.status, 503);
    assert_eq!(response.json()["error"], "Server stopping");
    response.expect_origin();
    fixture.finish().await;
}
