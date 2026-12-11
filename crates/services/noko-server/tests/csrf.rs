use async_graphql::async_trait::async_trait;
use axum::response::Response;
use bytes::Bytes;
use http::{HeaderMap, header};
use http_body_util::BodyExt;
use noko_server::{
    AdditionalRequest, AdditionalRoutes, AdmittedRequest, RequestMethod, Route,
    assets::{AssetLocations, AssetRoutes},
};
use std::{path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

async fn call(
    routes: &AssetRoutes,
    method: RequestMethod,
    route: Route,
    parts: &[&str],
) -> Response {
    routes
        .handle(AdditionalRequest {
            admission: AdmittedRequest {
                method,
                route,
                components: parts.iter().map(|s| (*s).into()).collect(),
                body_limit: 0,
                browser: false,
                bearer: None,
            },
            headers: &HeaderMap::new(),
            body: Bytes::new(),
            peer: "127.0.0.1:12".parse().unwrap(),
            cancelled: CancellationToken::new(),
        })
        .await
        .unwrap()
}
fn make_root(path: &Path, value: &str) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::write(path.join("index.html"), value).unwrap();
}
async fn body(response: Response) -> Bytes {
    response.into_body().collect().await.unwrap().to_bytes()
}

struct Sources;
#[async_trait]
impl noko_server::PrincipalSources for Sources {
    async fn plugin_token(&self, _: &str) -> noko_server::PluginAuthentication {
        noko_server::PluginAuthentication::Unrecognized
    }
    async fn client_token(
        &self,
        token: &str,
    ) -> Result<Option<noko_server::AuthenticatedPrincipal>, noko_server::PrincipalSourceError>
    {
        Ok(
            (token == "fixture-client-token").then(|| noko_server::AuthenticatedPrincipal {
                id: "client".into(),
                scope: noko_graphql::Scope::Operate,
                authoring: false,
            }),
        )
    }
    async fn browser_session(
        &self,
        headers: &HeaderMap,
    ) -> Result<Option<noko_server::AuthenticatedPrincipal>, noko_server::PrincipalSourceError>
    {
        Ok((headers
            .get(header::COOKIE)
            .and_then(|value| value.to_str().ok())
            == Some("noko_session=fixture"))
        .then(|| noko_server::AuthenticatedPrincipal {
            id: "browser".into(),
            scope: noko_graphql::Scope::Read,
            authoring: false,
        }))
    }
}

use noko_graphql::registry::{
    ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
    SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
    WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
    WorkflowRegistryProvider, WorkflowTargetInput,
};
struct Registry;
#[async_trait]
impl WorkflowRegistryProvider for Registry {
    async fn workflows(
        &self,
        _: &RegistryPrincipal,
        _: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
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
        Ok(WorkflowMutationPayload {
            accepted: true,
            overwritten: false,
            workflow: None,
            retired_workflows: vec![],
            errors: vec![],
        })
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

#[test]
fn csrf_tokens_are_random_lowercase_hex() {
    let first = noko_server::mint_csrf_token().unwrap();
    let second = noko_server::mint_csrf_token().unwrap();
    assert_eq!(first.len(), 64);
    assert!(
        first
            .iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
    );
    assert_ne!(first, second);
}

#[tokio::test]
async fn csrf_asset_bootstrap_and_head() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let original = "<!DOCTYPE html><html><head lang=\"en\"><title>Test</title></head></html>";
    make_root(&root, original);
    let locations = AssetLocations {
        explicit: Some(root.clone()),
        ..Default::default()
    };
    let token = noko_server::mint_csrf_token().unwrap();
    let meta = format!(
        "<meta name=\"noko-csrf\" content=\"{}\">",
        std::str::from_utf8(&token).unwrap()
    );
    let plain = AssetRoutes::new(&locations, None);
    assert_eq!(
        body(call(&plain, RequestMethod::Get, Route::Static, &[]).await).await,
        original
    );
    let routes = AssetRoutes::new(&locations, None).with_csrf_token(token);
    let get = call(&routes, RequestMethod::Get, Route::Static, &[]).await;
    assert_eq!(get.headers()[header::CACHE_CONTROL], "no-store");
    let get_body = body(get).await;
    let rendered = std::str::from_utf8(&get_body).unwrap();
    assert_eq!(rendered.matches(&meta).count(), 1);
    assert!(rendered.contains(&format!("<head lang=\"en\">{meta}")));
    let fallback = call(
        &routes,
        RequestMethod::Get,
        Route::Static,
        &["some", "route"],
    )
    .await;
    assert_eq!(fallback.headers()[header::CACHE_CONTROL], "no-store");
    assert_eq!(body(fallback).await, get_body);
    let head = call(&routes, RequestMethod::Head, Route::Static, &[]).await;
    assert_eq!(
        head.headers()[header::CONTENT_LENGTH],
        get_body.len().to_string()
    );
    assert!(body(head).await.is_empty());
    std::fs::write(
        root.join("index.html"),
        "<!DOCTYPE html><html><body>Test</body></html>",
    )
    .unwrap();
    let without_head = body(call(&routes, RequestMethod::Get, Route::Static, &[]).await).await;
    assert!(
        std::str::from_utf8(&without_head)
            .unwrap()
            .starts_with(&format!("<!DOCTYPE html>{meta}"))
    );
}

#[tokio::test]
async fn csrf_http_application_browser_and_bearer_gate() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let token = noko_server::mint_csrf_token().unwrap();
    let token_text = std::str::from_utf8(&token).unwrap().to_owned();
    let schema = Arc::new(noko_graphql::GraphqlSchema::new(
        noko_graphql::HostSurfaceProfile::ServeMachine,
        Arc::new(Registry),
    ));
    let app = noko_server::HttpApplication::new(
        noko_server::ServerAdmission {
            authority: "fixture.local".into(),
            origin: "http://fixture.local".into(),
            csrf_token: token,
            anonymous_scope: None,
        },
        schema,
        Arc::new(Sources),
        noko_server::ServerIdentity::new(
            uuid::Uuid::parse_str("8a196e18-5cdc-4f8c-9a61-aac750daa063").unwrap(),
            "Fixture",
        )
        .unwrap(),
    );
    let app = app.with_bootstrap_source(noko_server::BootstrapSource {
        profile: "fixture".into(),
        capabilities: vec!["workflows".into()],
        configured_port: Some(address.port()),
        revision: 7,
    });
    let cancel = CancellationToken::new();
    let server = tokio::spawn(noko_server::serve(
        listener,
        Arc::new(app),
        noko_server::ConnectionLimits::default(),
        cancel.clone(),
    ));
    let mut bootstrap = tokio::net::TcpStream::connect(address).await.unwrap();
    bootstrap
        .write_all(
            b"GET /api/v1/bootstrap HTTP/1.1\r\nHost: fixture.local\r\nConnection: close\r\n\r\n",
        )
        .await
        .unwrap();
    let mut bootstrap_wire = Vec::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(4),
        bootstrap.read_to_end(&mut bootstrap_wire),
    )
    .await
    .unwrap()
    .unwrap();
    let bootstrap_wire = String::from_utf8(bootstrap_wire).unwrap();
    assert!(
        bootstrap_wire.starts_with("HTTP/1.1 200"),
        "{bootstrap_wire}"
    );
    assert!(
        bootstrap_wire.contains("cache-control: no-store"),
        "{bootstrap_wire}"
    );
    let response: serde_json::Value =
        serde_json::from_str(bootstrap_wire.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(
        response,
        serde_json::json!({
            "apiVersion": "v1", "hostKind": "server", "profile": "fixture",
            "csrfToken": token_text, "revision": 7, "capabilities": ["workflows"],
            "server": {"revision": 7, "isEnabled": true, "configuredPort": address.port(),
                "boundPort": address.port(), "restartRequired": false, "state": "running"}
        })
    );
    let bootstrap_token = response["csrfToken"].as_str().unwrap();
    // A browser mutation must get past the CSRF gate using the returned token.
    // The read-only principal is rejected by authorization after the CSRF gate.
    let body = r#"{"query":"mutation { deleteMutableWorkflow(input: { target: { workflowId: \"missing\" } }) { accepted } }"}"#;
    for (headers, expected, error) in [
        (
            "Origin: http://fixture.local\r\n".to_owned(),
            "HTTP/1.1 403",
            "invalid_csrf",
        ),
        (
            format!("Origin: http://fixture.local\r\nCookie: noko_session=fixture\r\nX-Noko-CSRF: {bootstrap_token}\r\n"),
            "HTTP/1.1 403",
            "scope_insufficient",
        ),
        (
            format!("Origin: http://fixture.local\r\nCookie: noko_session=fixture\r\nX-Riela-CSRF: {bootstrap_token}\r\n"),
            "HTTP/1.1 403",
            "scope_insufficient",
        ),
        (
            "Authorization: Bearer fake-token\r\n".to_owned(),
            "HTTP/1.1 401",
            "invalid_api_key",
        ),
        (
            "Authorization: Bearer fixture-client-token\r\n".to_owned(),
            "HTTP/1.1 200",
            "\"accepted\":true",
        ),
        (
            "Origin: http://hostile.example\r\nAuthorization: Bearer fixture-client-token\r\n".to_owned(),
            "HTTP/1.1 403",
            "invalid_origin",
        ),
        (
            "Origin: http://fixture.local\r\nAuthorization: Bearer fixture-client-token\r\n".to_owned(),
            "HTTP/1.1 403",
            "invalid_csrf",
        ),
        (
            "Origin: http://fixture.local\r\nX-Noko-CSRF: wrong\r\nAuthorization: Bearer fixture-client-token\r\n".to_owned(),
            "HTTP/1.1 403",
            "invalid_csrf",
        ),
        (
            format!("Origin: http://fixture.local\r\nX-Noko-CSRF: {bootstrap_token}\r\nAuthorization: Bearer fixture-client-token\r\n"),
            "HTTP/1.1 200",
            "\"accepted\":true",
        ),
        (
            format!("Origin: http://fixture.local\r\nX-Noko-CSRF: {bootstrap_token}\r\nCookie: noko_session=fixture\r\nAuthorization: Bearer fake-token\r\n"),
            "HTTP/1.1 401",
            "invalid_api_key",
        ),
        (String::new(), "HTTP/1.1 401", "invalid_api_key"),
    ] {
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        stream.write_all(format!("POST /graphql HTTP/1.1\r\nHost: fixture.local\r\nConnection: close\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        let mut bytes = Vec::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(4),
            stream.read_to_end(&mut bytes),
        )
        .await
        .unwrap()
        .unwrap();
        let wire = String::from_utf8(bytes).unwrap();
        assert!(wire.starts_with(expected), "unexpected status: {wire}");
        assert!(wire.contains(error), "unexpected rejection: {wire}");
        if error == "scope_insufficient" {
            assert!(!wire.contains("invalid_csrf"), "{wire}");
        }
    }
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    stream.write_all(format!("POST /graphql HTTP/1.1\r\nHost: fixture.local\r\nConnection: close\r\nContent-Type: text/plain\r\nOrigin: http://fixture.local\r\nX-Noko-CSRF: {bootstrap_token}\r\nAuthorization: Bearer fixture-client-token\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
    let mut bytes = Vec::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(4),
        stream.read_to_end(&mut bytes),
    )
    .await
    .unwrap()
    .unwrap();
    let wire = String::from_utf8(bytes).unwrap();
    assert!(wire.starts_with("HTTP/1.1 415"), "{wire}");
    assert!(wire.contains("json_content_type_required"), "{wire}");
    cancel.cancel();
    server.await.unwrap().unwrap();
}
