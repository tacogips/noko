#![cfg(unix)]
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
#[allow(unused_imports)]
use noko_server::{
    AuthenticatedPrincipal, ConnectionLimits, HTTP_MAX_HEADER_BYTES, HttpApplication,
    PluginAuthentication, PrincipalSourceError, PrincipalSources, ServerAdmission, ServerIdentity,
    bind_address, serve,
};
#[allow(unused_imports)]
use serde_json::{Value, json};
#[allow(unused_imports)]
use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
#[allow(unused_imports)]
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    sync::Notify,
    task::JoinHandle,
    time::timeout,
};
#[allow(unused_imports)]
use tokio_util::sync::CancellationToken;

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

fn application() -> Arc<HttpApplication> {
    let schema = Arc::new(GraphqlSchema::new(
        HostSurfaceProfile::ServeMachine,
        Arc::new(Registry::default()),
    ));
    Arc::new(HttpApplication::new(
        ServerAdmission {
            authority: "fixture.local".into(),
            origin: "http://fixture.local".into(),
            csrf_token: b"csrf-fixture".to_vec(),
            anonymous_scope: None,
        },
        schema,
        Arc::new(Sources::default()),
        ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture server").unwrap(),
    ))
}

#[tokio::test]
async fn unix_listener_mode_is_0600() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("socket");
    let _listener = noko_server::bind_private_unix(&path).unwrap();
    assert_eq!(
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o600
    );
}
#[tokio::test]
async fn unix_listener_refuses_non_socket_path() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("file");
    std::fs::write(&path, "keep").unwrap();
    assert!(noko_server::bind_private_unix(&path).is_err());
    assert_eq!(std::fs::read(path).unwrap(), b"keep");
}
#[tokio::test]
async fn unix_listener_serves_health() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("socket");
    let listener = noko_server::bind_private_unix(&path).unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(noko_server::serve_unix(
        listener,
        application(),
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let mut client = tokio::net::UnixStream::connect(path).await.unwrap();
    client
        .write_all(b"GET /healthz HTTP/1.1\r\nHost: fixture.local\r\n\r\n")
        .await
        .unwrap();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    stop.cancel();
    server.await.unwrap().unwrap();
}
#[tokio::test]
async fn unix_listener_shutdown_drains() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("socket");
    let listener = noko_server::bind_private_unix(&path).unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(noko_server::serve_unix(
        listener,
        application(),
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let mut client = tokio::net::UnixStream::connect(path).await.unwrap();
    client
        .write_all(b"GET /healthz HTTP/1.1\r\n")
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(30)).await;
    stop.cancel();
    let mut response = String::new();
    client.read_to_string(&mut response).await.unwrap();
    assert!(response.starts_with("HTTP/1.1 503"), "{response}");
    tokio::time::timeout(Duration::from_secs(6), server)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}
