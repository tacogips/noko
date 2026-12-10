//! Full server fixture with the production overview and passkey route adapters.
use async_graphql::async_trait::async_trait;
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile,
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState, WorkflowFilter,
        WorkflowMutationPayload, WorkflowRegistryEntry, WorkflowRegistryErrorCode,
        WorkflowRegistryProvider, WorkflowTargetInput,
    },
};
use noko_server::{
    ConnectionLimits, HostPrincipalSources, HttpApplication, ServerAdmission, ServerIdentity,
    api_keys::ApiKeyStore, console::ConsoleHost, overview::OverviewRoutes,
    passkey_http::PasskeyRoutes, passkeys::PasskeyService, serve,
};
use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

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

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn contract_routes_are_served_and_unknown_path_is_missing() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path().canonicalize().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let passkeys = Arc::new(PasskeyService::new(&home, "http://localhost").unwrap());
    let principals = Arc::new(HostPrincipalSources::new(
        noko_plugin::invocation::PluginInvocationRegistry::new(),
        Arc::new(ApiKeyStore::new(&home).unwrap()),
        clock.clone(),
        std::time::Instant::now,
    ));
    let overview = Arc::new(OverviewRoutes::new(ConsoleHost::default(), None));
    let routes = Arc::new(PasskeyRoutes::new(passkeys, clock, Some(overview)));
    let schema = Arc::new(GraphqlSchema::new(
        HostSurfaceProfile::ServeMachine,
        Arc::new(Registry),
    ));
    let app = Arc::new(
        HttpApplication::new(
            ServerAdmission {
                authority: "localhost".into(),
                origin: "http://localhost".into(),
                csrf_token: b"fixture".to_vec(),
                anonymous_scope: None,
            },
            schema,
            principals,
            ServerIdentity::new(
                "8a196e18-5cdc-4f8c-9a61-aac750daa063".parse().unwrap(),
                "fixture",
            )
            .unwrap(),
        )
        .with_additional_routes(routes),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(serve(
        listener,
        app,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let status = |method: &str, path: &str| {
        let mut stream = TcpStream::connect(addr).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        write!(stream, "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 0\r\n\r\n").unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        response
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse::<u16>()
            .unwrap()
    };
    let contract = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/contracts/routes.txt"),
    )
    .unwrap();
    assert!(
        !contract.trim().is_empty(),
        "route contract must not be empty"
    );
    let mut rejected = Vec::new();
    for line in contract.lines() {
        let (method, path) = line.split_once(' ').expect("METHOD path");
        let code = status(method, path);
        if code == 404 || code == 405 {
            rejected.push(format!("{line} returned {code}"));
        }
    }
    let unknown = status("GET", "/api/unknown-contract-route");
    stop.cancel();
    server.await.unwrap().unwrap();
    assert_eq!(unknown, 404);
    assert!(rejected.is_empty(), "unserved routes: {rejected:?}");
}
