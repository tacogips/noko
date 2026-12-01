use noko_adapter::{gmail_workflow::GmailWorkflowCommand, workflow_plugin::WorkflowCommand};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn target(action: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::ManifestAction {
        package_id: "gmail".into(),
        action_name: action.into(),
        version: "0.1.0".into(),
        integrity_digest: "fixture".into(),
    }
}
fn project(
    action: &str,
    config: &Value,
    input: Value,
) -> Result<noko_adapter::workflow_plugin::WorkflowCommandRequest, noko_session::AdapterError> {
    GmailWorkflowCommand.project(
        &target(action),
        &PluginExecutionRequest {
            operation_id: "fixture".into(),
            input,
            attachments: vec![],
            cancel: CancellationToken::new(),
        },
        PluginAuthoredContext {
            version: Some("1"),
            config: config.as_object(),
        },
    )
}
#[test]
fn translates_registered_read_and_filters_input() {
    let config = json!({"operation":"message.get"});
    let result = project(
        "read",
        &config,
        json!({"id":"fixture-123", "access_token":"ignored", "unrelated":"ignored"}),
    )
    .unwrap();
    assert_eq!(result.arguments, ["message", "get", "--id", "fixture-123"]);
    assert!(result.stdin.is_none());
    assert!(project("read", &config, json!({"id":"a".repeat(128)})).is_ok());
    assert!(project("read", &config, json!({"id":"a".repeat(129)})).is_err());
    for (action, config, input) in [
        (
            "send",
            json!({"operation":"message.get"}),
            json!({"id":"fixture"}),
        ),
        (
            "read",
            json!({"operation":"message.send"}),
            json!({"id":"fixture"}),
        ),
        (
            "read",
            json!({"operation":"message.get","other":true}),
            json!({"id":"fixture"}),
        ),
        (
            "read",
            json!({"operation":"message.get"}),
            json!({"id":"../other"}),
        ),
    ] {
        assert!(project(action, &config, input).is_err());
    }
}
#[test]
fn output_filters_fields_and_rejects_failure() {
    let output = br#"{"ok":true,"data":{"id":"fixture","threadId":"thread","snippet":"hello","secret":"discard"}}"#;
    assert_eq!(
        GmailWorkflowCommand
            .output(&target("read"), output)
            .unwrap(),
        json!({"data":{"id":"fixture","threadId":"thread","snippet":"hello"}})
    );
    assert!(
        GmailWorkflowCommand
            .output(&target("read"), br#"{"ok":false,"data":{}}"#)
            .is_err()
    );
    assert!(
        GmailWorkflowCommand
            .output(&target("send"), output)
            .is_err()
    );
}

#[tokio::test]
async fn authored_reader_logic_uses_synthetic_loopback_and_rejects_auth_errors() {
    use http::{HeaderMap, StatusCode};
    use noko_plugin_gmail_core::{
        client::{GmailHttpError, GmailResponse},
        message::{MESSAGE_RESPONSE_LIMIT, MessageError, MessageTransport, run_reader},
    };
    use std::{
        future::Future,
        io::{Read, Write},
        net::{TcpListener, TcpStream},
        pin::Pin,
        thread,
    };
    struct Loopback {
        address: std::net::SocketAddr,
    }
    impl MessageTransport for Loopback {
        fn get<'a>(
            &'a self,
            url: &'a str,
            headers: HeaderMap,
            _: &'a CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>>
        {
            Box::pin(async move {
                let path = url
                    .strip_prefix("https://gmail.googleapis.com")
                    .ok_or(GmailHttpError::InvalidRequest)?;
                let bearer = headers
                    .get("authorization")
                    .and_then(|v| v.to_str().ok())
                    .ok_or(GmailHttpError::InvalidRequest)?;
                let mut socket =
                    TcpStream::connect(self.address).map_err(|_| GmailHttpError::InvalidRequest)?;
                write!(
                    socket,
                    "GET {path} HTTP/1.1\r\nAuthorization: {bearer}\r\nConnection: close\r\n\r\n"
                )
                .map_err(|_| GmailHttpError::InvalidRequest)?;
                let mut bytes = Vec::new();
                socket
                    .take(MESSAGE_RESPONSE_LIMIT + 1024)
                    .read_to_end(&mut bytes)
                    .map_err(|_| GmailHttpError::InvalidRequest)?;
                let split = bytes
                    .windows(4)
                    .position(|w| w == b"\r\n\r\n")
                    .ok_or(GmailHttpError::InvalidRequest)?;
                let status = if bytes.starts_with(b"HTTP/1.1 200") {
                    StatusCode::OK
                } else {
                    StatusCode::UNAUTHORIZED
                };
                let body = bytes[split + 4..].to_vec();
                if body.len() as u64 > MESSAGE_RESPONSE_LIMIT {
                    return Err(GmailHttpError::InvalidRequest);
                }
                Ok(GmailResponse {
                    status,
                    headers: HeaderMap::new(),
                    body,
                })
            })
        }
    }
    for status in [200, 401] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") && request.len() < 2048 {
                let mut byte = [0];
                socket.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            let request = std::str::from_utf8(&request).unwrap();
            assert!(request.starts_with("GET /gmail/v1/users/me/messages/fixture-001?format=metadata&fields=id,threadId,snippet HTTP/1.1\r\n"));
            assert!(request.contains("Authorization: Bearer fixture-token\r\n"));
            assert!(!request.contains("ignored-token"));
            let body = if status == 200 {
                r#"{"id":"fixture-001","threadId":"fixture-thread","snippet":"Synthetic message","payload":"discard"}"#
            } else {
                "{}"
            };
            write!(socket, "HTTP/1.1 {status} fixture\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        });
        let config = json!({"operation":"message.get"});
        let projected = project(
            "read",
            &config,
            json!({"id":"fixture-001","access_token":"ignored-token"}),
        )
        .unwrap();
        let result = run_reader(
            &projected.arguments,
            "fixture-token",
            &Loopback { address },
            &CancellationToken::new(),
        )
        .await;
        server.join().unwrap();
        if status == 200 {
            let bytes = serde_json::to_vec(&result.unwrap()).unwrap();
            assert_eq!(
                GmailWorkflowCommand
                    .output(&target("read"), &bytes)
                    .unwrap(),
                json!({"data":{"id":"fixture-001","threadId":"fixture-thread","snippet":"Synthetic message"}})
            );
        } else {
            assert!(matches!(result, Err(MessageError::AuthRequired)));
        }
    }
}
