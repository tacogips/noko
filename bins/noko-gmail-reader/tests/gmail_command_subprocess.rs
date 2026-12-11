#![cfg(any(target_os = "macos", target_os = "linux"))]

use std::{
    future::Future,
    io::{Read, Write},
    net::{Ipv4Addr, TcpListener, TcpStream},
    pin::Pin,
    process::Command,
    thread,
    time::Duration,
};

use http::{HeaderMap, StatusCode};
use noko_adapter::{gmail_workflow::GmailWorkflowCommand, workflow_plugin::WorkflowCommand};
use noko_plugin_gmail_core::{
    client::{GmailHttpError, GmailResponse},
    message::{MESSAGE_RESPONSE_LIMIT, MessageError, MessageTransport},
};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::json;
use tokio_util::sync::CancellationToken;

#[path = "../src/reader_command.rs"]
mod reader_command;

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
            let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, self.0))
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
            if body.len() as u64 > MESSAGE_RESPONSE_LIMIT {
                return Err(GmailHttpError::InvalidRequest);
            }
            let status = if bytes.starts_with(b"HTTP/1.1 200 ") {
                StatusCode::OK
            } else {
                StatusCode::SERVICE_UNAVAILABLE
            };
            Ok(GmailResponse {
                status,
                headers: HeaderMap::new(),
                body: body.to_vec(),
            })
        })
    }
}

// The subprocess uses the production command helper with a test-only loopback transport.
#[tokio::test]
#[ignore = "child fixture; invoked explicitly by the authored test"]
async fn reader_process_fixture() {
    let port = std::env::var("NOKO_TEST_GMAIL_PORT")
        .unwrap()
        .parse()
        .unwrap();
    let args: Vec<String> = (1..=4)
        .map(|index| std::env::var(format!("NOKO_TEST_GMAIL_ARG_{index}")).unwrap())
        .collect();
    let result = reader_command::execute(
        &args,
        "fixture-gmail-token-not-valid",
        &LoopbackOnly(port),
        &CancellationToken::new(),
    )
    .await;
    match (
        std::env::var("NOKO_TEST_GMAIL_CASE").unwrap().as_str(),
        result,
    ) {
        ("status", Err(MessageError::Status)) => println!("NOKO_TEST_ERROR=status"),
        ("oversized", Err(MessageError::Transport(GmailHttpError::InvalidRequest))) => {
            println!("NOKO_TEST_ERROR=oversized")
        }
        (_, other) => panic!("unexpected reader result: {other:?}"),
    }
}

#[tokio::test]
async fn registered_gmail_read_rejects_unsuccessful_status() {
    exercise_authored_reader("status").await;
}

#[tokio::test]
async fn registered_gmail_read_rejects_oversized_response() {
    exercise_authored_reader("oversized").await;
}

async fn exercise_authored_reader(case: &'static str) {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let server = thread::spawn(move || {
        let deadline = std::time::Instant::now() + Duration::from_secs(15);
        let (mut connection, _) = loop {
            match listener.accept() {
                Ok(connection) => break connection,
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        && std::time::Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(10))
                }
                Err(error) => panic!("loopback server failed: {error}"),
            }
        };
        connection.set_nonblocking(false).unwrap();
        connection
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") && request.len() < 8192 {
            let mut byte = [0];
            connection.read_exact(&mut byte).unwrap();
            request.push(byte[0]);
        }
        let request = String::from_utf8(request).unwrap();
        assert!(request.starts_with("GET /gmail/v1/users/me/messages/fixture-001?format=metadata&fields=id,threadId,snippet HTTP/1.1\r\n"));
        assert!(request.contains("Authorization: Bearer fixture-gmail-token-not-valid\r\n"));
        assert_eq!(request.matches("Authorization:").count(), 1);
        assert!(!request.contains("must-not-appear"));
        let body = match case {
            "status" => "synthetic-provider-error".to_owned(),
            "oversized" => "x".repeat(MESSAGE_RESPONSE_LIMIT as usize + 1),
            _ => unreachable!(),
        };
        let status = if case == "status" {
            "503 Unavailable"
        } else {
            "200 OK"
        };
        write!(
            connection,
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    });
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "gmail".into(),
        action_name: "read".into(),
        version: "0.1.0".into(),
        integrity_digest: "fixture".into(),
    };
    let config = json!({"operation":"message.get"});
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({"id":"fixture-001", "access_token":"must-not-appear", "unrelated":"must-not-appear"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let projected = GmailWorkflowCommand
        .project(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
        )
        .unwrap();
    let home = tempfile::tempdir().expect("temporary home");
    let mut command = Command::new(std::env::current_exe().unwrap());
    command
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_TEST_GMAIL_PORT", port.to_string())
        .env("NOKO_TEST_GMAIL_CASE", case)
        .args([
            "--exact",
            "reader_process_fixture",
            "--ignored",
            "--nocapture",
        ]);
    for (index, arg) in projected.arguments.iter().enumerate() {
        command.env(format!("NOKO_TEST_GMAIL_ARG_{}", index + 1), arg);
    }
    let output = command.output().unwrap();
    server.join().unwrap();
    assert!(
        output.status.success(),
        "fixture failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.contains("1 passed"));
    assert!(stdout.contains(&format!("NOKO_TEST_ERROR={case}")));
    assert!(!stdout.contains("synthetic-provider-error"));
}
