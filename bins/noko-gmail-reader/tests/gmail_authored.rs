#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::{
    collections::BTreeMap,
    fs,
    future::Future,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    pin::Pin,
    sync::mpsc,
    thread,
    time::Duration,
};

use http::{HeaderMap, StatusCode};
use noko_adapter::gmail_workflow::{GmailReadRouter, GmailWorkflowCommand};
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowBinding, WorkflowPluginAdapter,
    launch_options::{WorkflowLaunchContext, WorkflowLaunchGrant, WorkflowLaunchPolicy},
};
use noko_plugin_gmail_core::{
    client::{GmailHttpError, GmailResponse},
    message::{MESSAGE_RESPONSE_LIMIT, MessageTransport},
};
use noko_sandbox::NetworkPolicy;

#[path = "../src/reader_command.rs"]
mod reader_command;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::Platform,
    registry::PluginStore,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::json;
use tokio_util::sync::CancellationToken;

struct LoopbackOnly(u16);
impl MessageTransport for LoopbackOnly {
    fn get<'a>(
        &'a self,
        url: &'a str,
        headers: HeaderMap,
        _: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>> {
        Box::pin(async move {
            let path = url
                .strip_prefix("https://gmail.googleapis.com")
                .ok_or(GmailHttpError::InvalidRequest)?;
            let authorization = headers
                .get(http::header::AUTHORIZATION)
                .ok_or(GmailHttpError::InvalidRequest)?
                .to_str()
                .map_err(|_| GmailHttpError::InvalidRequest)?;
            let mut stream = TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, self.0))
                .map_err(|_| GmailHttpError::InvalidRequest)?;
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .map_err(|_| GmailHttpError::InvalidRequest)?;
            write!(stream, "GET {path} HTTP/1.1\r\nHost: localhost\r\nAuthorization: {authorization}\r\nConnection: close\r\n\r\n").map_err(|_| GmailHttpError::InvalidRequest)?;
            let mut bytes = Vec::new();
            stream
                .take(MESSAGE_RESPONSE_LIMIT + 1025)
                .read_to_end(&mut bytes)
                .map_err(|_| GmailHttpError::InvalidRequest)?;
            let split = bytes
                .windows(4)
                .position(|w| w == b"\r\n\r\n")
                .ok_or(GmailHttpError::InvalidRequest)?;
            let body = &bytes[split + 4..];
            if body.len() as u64 > MESSAGE_RESPONSE_LIMIT || !bytes.starts_with(b"HTTP/1.1 200 ") {
                return Err(GmailHttpError::InvalidRequest);
            }
            Ok(GmailResponse {
                status: StatusCode::OK,
                headers: HeaderMap::new(),
                body: body.to_vec(),
            })
        })
    }
}

// Invoked in a separate, sandboxed process by the reader test wrapper. The only
// injectable address is a loopback port, and the credential is a fixed fixture.
#[tokio::test]
#[ignore = "child fixture; invoked explicitly by the authored test"]
async fn reader_process_fixture() {
    let port = std::env::var("NOKO_TEST_GMAIL_PORT").expect("fixture port is required");
    let port: u16 = port.parse().unwrap();
    let args: Vec<String> = (1..=4)
        .map(|index| std::env::var(format!("NOKO_TEST_GMAIL_ARG_{index}")).unwrap())
        .collect();
    let output = reader_command::execute(
        &args,
        "fixture-gmail-token-not-valid",
        &LoopbackOnly(port),
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    println!("NOKO_TEST_RESULT={output}");
}

struct LoopbackGrant(PathBuf);
impl WorkflowLaunchPolicy for LoopbackGrant {
    fn grant(&self, _: WorkflowLaunchContext<'_>) -> Option<WorkflowLaunchGrant> {
        Some(WorkflowLaunchGrant {
            workflow_paths: noko_plugin::launcher::PluginWorkflowPaths {
                allowed_read_roots: vec![self.0.clone()],
                ..Default::default()
            },
            workflow_session_id: None,
            network: NetworkPolicy::EgressAllowed,
        })
    }
}

struct NoBuiltins;
impl BuiltinWorkflow for NoBuiltins {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected builtin".into())) })
    }
}
#[tokio::test]
async fn registered_gmail_read_dispatches_authored_filtered_synthetic_request() {
    let scratch = tempfile::Builder::new()
        .prefix("nk-ga.")
        .tempdir_in("/tmp")
        .unwrap();
    let root = scratch.path().canonicalize().unwrap();
    let app = root.join("app");
    let owner = root.join("owner");
    let bins = root.join("bin");
    let store_root = root.join("private");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    fs::create_dir(&bins).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let server = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = server.local_addr().unwrap().port();
    server.set_nonblocking(true).unwrap();
    let (send, receive) = mpsc::channel();
    let server_thread = thread::spawn(move || {
        let deadline = std::time::Instant::now() + Duration::from_secs(15);
        loop {
            match server.accept() {
                Ok((mut connection, _)) => {
                    connection.set_nonblocking(false).unwrap();
                    connection
                        .set_read_timeout(Some(Duration::from_secs(5)))
                        .unwrap();
                    let mut request = Vec::new();
                    let mut byte = [0];
                    while !request.ends_with(b"\r\n\r\n") && request.len() < 8192 {
                        connection.read_exact(&mut byte).unwrap();
                        request.push(byte[0]);
                    }
                    send.send(String::from_utf8(request).unwrap()).unwrap();
                    let body = r#"{"id":"fixture-001","threadId":"fixture-thread","snippet":"Invented message","payload":{"body":"must-not-appear"}}"#;
                    write!(
                        connection,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    )
                    .unwrap();
                    break;
                }
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        && std::time::Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(10))
                }
                Err(error) => panic!("loopback server failed: {error}"),
            }
        }
    });
    let executable = std::env::current_exe().unwrap().canonicalize().unwrap();
    let script = format!(
        r#"#!/bin/sh
[ "$#" -eq 4 ] && [ "$1" = message ] && [ "$2" = get ] && [ "$3" = --id ] && [ "$4" = fixture-001 ] || exit 2
output=$(/usr/bin/env -i NOKO_TEST_GMAIL_PORT={port} NOKO_TEST_GMAIL_ARG_1="$1" NOKO_TEST_GMAIL_ARG_2="$2" NOKO_TEST_GMAIL_ARG_3="$3" NOKO_TEST_GMAIL_ARG_4="$4" '{}' --exact reader_process_fixture --ignored --nocapture) || exit 3
printf '%s\n' "$output" | /usr/bin/grep -q '1 passed' || exit 4
printf '%s\n' "$output" | /usr/bin/sed -n 's/^.*NOKO_TEST_RESULT=//p'
"#,
        executable.display().to_string().replace('\'', "'\\''")
    );
    for name in [
        "noko-gmail-reader",
        "noko-gmail-draft",
        "noko-gmail-sender",
        "noko-gmail-threads",
        "noko-gmail-message-box",
    ] {
        let path = bins.join(name);
        fs::write(&path, &script).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../crates/plugins/gmail")
        .canonicalize()
        .unwrap();
    let store = PluginStore::create(&store_root).unwrap();
    let platform = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => Platform::DarwinArm64,
        ("macos", "x86_64") => Platform::DarwinX64,
        ("linux", "aarch64") => Platform::LinuxArm64,
        ("linux", "x86_64") => Platform::LinuxX64,
        _ => panic!("unsupported fixture platform"),
    };
    let admission = PluginAdmission::new(platform, "0.1.0".parse().unwrap(), Some(&bins)).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "gmail".into(),
        action_name: "read".into(),
        version: "0.1.0".into(),
        integrity_digest: record.manifest_digest().to_string(),
    };
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: app,
        owner_home: owner,
        worker_executable: PathBuf::from("/usr/bin/true"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    };
    let bindings = [WorkflowBinding {
        workflow: "noko/gmail-read".into(),
        package: "gmail".into(),
        action: "read".into(),
    }];
    let stores = [&store];
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &bindings,
        commands: &GmailReadRouter(std::sync::Arc::new(GmailWorkflowCommand)),
        builtins: &NoBuiltins,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    adapter.resolve(&target).unwrap();
    let mut wrong = target.clone();
    if let AuthorizedPluginTarget::ManifestAction {
        integrity_digest, ..
    } = &mut wrong
    {
        *integrity_digest = "0".repeat(64);
    }
    assert!(adapter.resolve(&wrong).is_err());
    let config = json!({"operation":"message.get"});
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({"id":"fixture-001", "access_token":"must-not-appear", "unrelated":"must-not-appear"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    assert!(
        adapter
            .execute_authored(&wrong, &request, authored)
            .await
            .is_err()
    );
    let grant = LoopbackGrant(executable.parent().unwrap().to_owned());
    let trusted = adapter.with_launch_policy(&grant);
    let workflow_id = "fixture-workflow".parse().unwrap();
    let result = trusted
        .execute_for_workflow(&target, &request, authored, &workflow_id)
        .await
        .unwrap();
    let observed = receive.recv_timeout(Duration::from_secs(5)).unwrap();
    server_thread.join().unwrap();
    assert!(observed.starts_with("GET /gmail/v1/users/me/messages/fixture-001?format=metadata&fields=id,threadId,snippet HTTP/1.1\r\n"));
    assert!(observed.contains("Authorization: Bearer fixture-gmail-token-not-valid\r\n"));
    assert_eq!(observed.matches("Authorization:").count(), 1);
    assert!(serde_json::to_vec(&result.output).unwrap().len() <= MESSAGE_RESPONSE_LIMIT as usize);
    assert_eq!(
        result.output,
        json!({"data":{"id":"fixture-001","threadId":"fixture-thread","snippet":"Invented message"}})
    );
}
