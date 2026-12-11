use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use bytes::Bytes;
use http::{HeaderMap, StatusCode, header};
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

#[tokio::test]
async fn root_priority_cache_and_head() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let explicit = root.join("explicit");
    let bundle = root.join("bundle");
    let exe = root.join("bin");
    let cwd = root.join("cwd");
    for (path, value) in [
        (explicit.clone(), "explicit"),
        (bundle.join("Web"), "bundle"),
        (root.join("Resources/Web"), "resources"),
        (exe.join("Web"), "exe"),
        (root.join("share/noko/web"), "noko"),
        (root.join("share/riela/web"), "legacy"),
        (cwd.join("web/dist"), "dev"),
    ] {
        make_root(&path, value);
    }
    std::fs::write(explicit.join("app.1234abcd.js"), b"script").unwrap();
    let mut locations = AssetLocations {
        explicit: Some(explicit.clone()),
        bundle: Some(bundle),
        executable_dir: Some(exe),
        working_dir: Some(cwd),
    };
    let routes = AssetRoutes::new(&locations, None);
    let index = call(&routes, RequestMethod::Get, Route::Static, &[]).await;
    assert_eq!(index.headers()[header::CACHE_CONTROL], "no-cache");
    assert_eq!(body(index).await, "explicit");
    let asset = call(
        &routes,
        RequestMethod::Head,
        Route::Static,
        &["app.1234abcd.js"],
    )
    .await;
    assert_eq!(
        asset.headers()[header::CACHE_CONTROL],
        "public, max-age=31536000, immutable"
    );
    assert_eq!(
        asset.headers()[header::CONTENT_TYPE],
        "text/javascript; charset=utf-8"
    );
    assert_eq!(asset.headers()[header::CONTENT_LENGTH], "6");
    assert!(body(asset).await.is_empty());
    assert_eq!(
        body(
            call(
                &routes,
                RequestMethod::Get,
                Route::Static,
                &["client-route"]
            )
            .await
        )
        .await,
        "explicit"
    );
    assert_eq!(
        call(&routes, RequestMethod::Get, Route::Static, &["missing.js"])
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    for (removed, expected) in [
        (explicit, "bundle"),
        (root.join("bundle/Web"), "resources"),
        (root.join("Resources/Web"), "exe"),
        (root.join("bin/Web"), "noko"),
        (root.join("share/noko/web"), "dev"),
    ] {
        std::fs::remove_dir_all(removed).unwrap();
        let current = AssetRoutes::new(&locations, None);
        assert_eq!(
            body(call(&current, RequestMethod::Get, Route::Static, &[]).await).await,
            expected
        );
    }
    locations.working_dir = None;
    assert_eq!(
        call(
            &AssetRoutes::new(&locations, None),
            RequestMethod::Get,
            Route::Static,
            &[]
        )
        .await
        .status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
}

#[tokio::test]
async fn legacy_riela_share_directory_is_never_selected() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    make_root(&root.join("share/riela/web"), "legacy");
    let locations = AssetLocations {
        executable_dir: Some(root.join("bin")),
        ..AssetLocations::default()
    };
    let routes = AssetRoutes::new(&locations, None);
    assert_eq!(
        call(&routes, RequestMethod::Get, Route::Static, &[])
            .await
            .status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
}

struct Next;
#[async_trait]
impl AdditionalRoutes for Next {
    async fn handle(&self, _: AdditionalRequest<'_>) -> Option<Response> {
        Some(Response::new(Body::from("next")))
    }
}

#[tokio::test]
async fn deny_invalid_and_reserved_and_forward_other_routes() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    make_root(&root, "index");
    let routes = AssetRoutes::new(
        &AssetLocations {
            explicit: Some(root),
            ..Default::default()
        },
        Some(Arc::new(Next)),
    );
    for path in [vec![".."], vec!["api"], vec!["note"], vec!["a/b"]] {
        assert_eq!(
            call(&routes, RequestMethod::Get, Route::Static, &path)
                .await
                .status(),
            StatusCode::NOT_FOUND
        );
    }
    assert_eq!(
        call(&routes, RequestMethod::Post, Route::Static, &[])
            .await
            .status(),
        StatusCode::METHOD_NOT_ALLOWED
    );
    assert_eq!(
        body(call(&routes, RequestMethod::Get, Route::Overview, &[]).await).await,
        "next"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn no_symlinks_in_roots_or_files_even_inside_root() {
    use std::os::unix::fs::symlink;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("real");
    make_root(&root, "index");
    std::fs::write(root.join("real.js"), "real").unwrap();
    symlink("real.js", root.join("link.js")).unwrap();
    symlink(&root, base.join("alias")).unwrap();
    symlink(&root, root.join("dir")).unwrap();
    let routes = AssetRoutes::new(
        &AssetLocations {
            explicit: Some(root),
            ..Default::default()
        },
        None,
    );
    for path in [
        vec!["link.js"],
        vec!["dir", "real.js"],
        vec!["dir", "route"],
    ] {
        for method in [RequestMethod::Get, RequestMethod::Head] {
            assert_eq!(
                call(&routes, method, Route::Static, &path).await.status(),
                StatusCode::NOT_FOUND
            );
        }
    }
    let unavailable = AssetRoutes::new(
        &AssetLocations {
            explicit: Some(base.join("alias")),
            ..Default::default()
        },
        None,
    );
    assert_eq!(
        call(&unavailable, RequestMethod::Get, Route::Static, &[])
            .await
            .status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
}

#[cfg(unix)]
#[tokio::test]
async fn head_uses_bounded_metadata_and_keeps_the_original_root_pinned() {
    const ASSET_CAP: u64 = 64 * 1024 * 1024;
    // Unix socket paths have a small platform limit; the suite's TMPDIR can be long.
    let short_temp_root = if cfg!(target_os = "macos") {
        "/private/tmp"
    } else {
        "/tmp"
    };
    let temp = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in(short_temp_root)
        .unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("assets");
    make_root(&root, "original");
    for (name, length) in [("bounded.bin", ASSET_CAP), ("oversized.bin", ASSET_CAP + 1)] {
        std::fs::File::create(root.join(name))
            .unwrap()
            .set_len(length)
            .unwrap();
    }
    let _socket = std::os::unix::net::UnixListener::bind(root.join("socket.bin")).unwrap();
    let routes = AssetRoutes::new(
        &AssetLocations {
            explicit: Some(root.clone()),
            ..Default::default()
        },
        None,
    );
    std::fs::rename(&root, base.join("original")).unwrap();
    make_root(&root, "replacement");

    let index = call(&routes, RequestMethod::Head, Route::Static, &["spa"]).await;
    assert_eq!(index.status(), StatusCode::OK);
    assert_eq!(index.headers()[header::CONTENT_LENGTH], "8");
    assert!(body(index).await.is_empty());
    let bounded = call(
        &routes,
        RequestMethod::Head,
        Route::Static,
        &["bounded.bin"],
    )
    .await;
    assert_eq!(bounded.status(), StatusCode::OK);
    assert_eq!(
        bounded.headers()[header::CONTENT_LENGTH],
        ASSET_CAP.to_string()
    );
    assert!(body(bounded).await.is_empty());
    for name in ["oversized.bin", "socket.bin"] {
        for method in [RequestMethod::Get, RequestMethod::Head] {
            assert_eq!(
                call(&routes, method, Route::Static, &[name]).await.status(),
                StatusCode::NOT_FOUND
            );
        }
    }
}

struct Sources;
#[async_trait]
impl noko_server::PrincipalSources for Sources {
    async fn plugin_token(&self, _: &str) -> noko_server::PluginAuthentication {
        noko_server::PluginAuthentication::Unrecognized
    }
    async fn client_token(
        &self,
        _: &str,
    ) -> Result<Option<noko_server::AuthenticatedPrincipal>, noko_server::PrincipalSourceError>
    {
        Ok(None)
    }
    async fn browser_session(
        &self,
        _: &HeaderMap,
    ) -> Result<Option<noko_server::AuthenticatedPrincipal>, noko_server::PrincipalSourceError>
    {
        Ok(None)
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

#[tokio::test]
async fn loopback_serves_assets_through_admission() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    make_root(&root, "loopback index");
    std::fs::write(root.join("page.1234abcd.HTML"), "html").unwrap();
    let assets = Arc::new(AssetRoutes::new(
        &AssetLocations {
            explicit: Some(root),
            ..Default::default()
        },
        Some(Arc::new(Next)),
    ));
    let html = call(
        &assets,
        RequestMethod::Get,
        Route::Static,
        &["page.1234abcd.HTML"],
    )
    .await;
    assert!(html.headers().get(header::CACHE_CONTROL).is_none());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let schema = Arc::new(noko_graphql::GraphqlSchema::new(
        noko_graphql::HostSurfaceProfile::ServeMachine,
        Arc::new(Registry),
    ));
    let app = noko_server::HttpApplication::new(
        noko_server::ServerAdmission {
            authority: "fixture.local".into(),
            origin: "http://fixture.local".into(),
            csrf_token: b"fixture".to_vec(),
            anonymous_scope: None,
        },
        schema,
        Arc::new(Sources),
        noko_server::ServerIdentity::new(
            uuid::Uuid::parse_str("8a196e18-5cdc-4f8c-9a61-aac750daa063").unwrap(),
            "Fixture",
        )
        .unwrap(),
    )
    .with_additional_routes(assets);
    let cancel = CancellationToken::new();
    let server = tokio::spawn(noko_server::serve(
        listener,
        Arc::new(app),
        noko_server::ConnectionLimits::default(),
        cancel.clone(),
    ));
    for (method, expect_body) in [("GET", true), ("HEAD", false)] {
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        stream
            .write_all(
                format!("{method} / HTTP/1.1\r\nHost: fixture.local\r\nConnection: close\r\n\r\n")
                    .as_bytes(),
            )
            .await
            .unwrap();
        let mut bytes = Vec::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(4),
            stream.read_to_end(&mut bytes),
        )
        .await
        .unwrap()
        .unwrap();
        let wire = String::from_utf8(bytes).unwrap();
        let (headers, body) = wire.split_once("\r\n\r\n").unwrap();
        assert!(headers.starts_with("HTTP/1.1 200"));
        assert!(
            headers
                .to_ascii_lowercase()
                .contains("content-security-policy: default-src 'self'")
        );
        assert!(
            headers
                .to_ascii_lowercase()
                .contains("cache-control: no-cache")
        );
        assert_eq!(body, if expect_body { "loopback index" } else { "" });
    }
    for path in ["/distributed/v1/worker", "/api/v1/pairing/redeem"] {
        for auth in ["", "Authorization: Bearer legacy-worker-token\r\n"] {
            let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
            stream.write_all(format!("POST {path} HTTP/1.1\r\nHost: fixture.local\r\n{auth}Content-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}").as_bytes()).await.unwrap();
            let mut bytes = Vec::new();
            tokio::time::timeout(
                std::time::Duration::from_secs(4),
                stream.read_to_end(&mut bytes),
            )
            .await
            .unwrap()
            .unwrap();
            let wire = String::from_utf8(bytes).unwrap();
            assert!(wire.starts_with("HTTP/1.1 404"), "{path}: {wire}");
            assert!(!wire.ends_with("next"), "{path} reached fallback");
        }
    }
    cancel.cancel();
    server.await.unwrap().unwrap();
}
