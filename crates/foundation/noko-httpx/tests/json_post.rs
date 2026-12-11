use noko_httpx::{ClientOptions, HttpxClient, HttpxError, JsonPost, RedirectPolicy, RedirectRules};
use tokio_util::sync::CancellationToken;
use url::Url;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_bytes, header, method, path},
};

#[tokio::test]
async fn post_json_sends_bearer_and_body() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/api"))
        .and(header("authorization", "Bearer example-token"))
        .and(header("content-type", "application/json"))
        .and(header("accept", "application/json"))
        .and(body_bytes(br#"{"value":1}"#.as_slice()))
        .respond_with(ResponseTemplate::new(201).set_body_string("ok"))
        .expect(1)
        .mount(&server)
        .await;
    let url = Url::parse(&format!("{}/api", server.uri())).unwrap();
    let response = HttpxClient::default()
        .post_json(
            JsonPost {
                url: &url,
                bearer: Some("example-token"),
                body: br#"{"value":1}"#.to_vec(),
                max_response_bytes: 10,
            },
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(response.status, 201);
    assert_eq!(response.body, b"ok");
}

#[tokio::test]
async fn post_json_refuses_redirect_without_forwarding_auth() {
    let server = MockServer::start().await;
    let destination = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(307).insert_header("location", destination.uri()))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&destination)
        .await;
    let url = Url::parse(&server.uri()).unwrap();
    let response = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::Follow(RedirectRules {
            keep_credentials_on_same_host: true,
            resend_body: true,
            ..Default::default()
        }),
        ..Default::default()
    })
    .post_json(
        JsonPost {
            url: &url,
            bearer: Some("example-token"),
            body: b"{}".to_vec(),
            max_response_bytes: 10,
        },
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(response.status, 307);
}

#[tokio::test]
async fn post_json_enforces_response_limit() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_string("large"))
        .mount(&server)
        .await;
    let url = Url::parse(&server.uri()).unwrap();
    let result = HttpxClient::default()
        .post_json(
            JsonPost {
                url: &url,
                bearer: None,
                body: vec![],
                max_response_bytes: 4,
            },
            &CancellationToken::new(),
        )
        .await;
    assert!(matches!(result, Err(HttpxError::BodyTooLarge { limit: 4 })));
}

#[test]
fn json_post_debug_redacts_bearer() {
    let url = Url::parse("https://example.test/").unwrap();
    let request = JsonPost {
        url: &url,
        bearer: Some("secret-token"),
        body: vec![],
        max_response_bytes: 10,
    };
    let output = format!("{request:?}");
    assert!(!output.contains("secret-token"));
    assert!(output.contains("[REDACTED]"));
}

async fn stalled_response() -> (
    Url,
    tokio::task::JoinHandle<()>,
    tokio::sync::oneshot::Receiver<()>,
) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
    let (headers_sent, headers_received) = tokio::sync::oneshot::channel();
    let task = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0; 2048];
        assert!(socket.read(&mut request).await.unwrap() > 0);
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
            .await
            .unwrap();
        let _ = headers_sent.send(());
        tokio::time::sleep(std::time::Duration::from_secs(5)).await;
    });
    (url, task, headers_received)
}

#[tokio::test]
async fn stalled_post_body_obeys_timeout_and_cancellation() {
    use std::time::Duration;
    for cancelled in [false, true] {
        let (url, server, headers_received) = stalled_response().await;
        let client = HttpxClient::new(ClientOptions {
            timeout: Some(Duration::from_millis(150)),
            ..Default::default()
        });
        let token = CancellationToken::new();
        if cancelled {
            let cancel = token.clone();
            tokio::spawn(async move {
                headers_received.await.unwrap();
                tokio::time::sleep(Duration::from_millis(40)).await;
                cancel.cancel();
            });
        }
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            client.post_json(
                JsonPost {
                    url: &url,
                    bearer: None,
                    body: vec![],
                    max_response_bytes: 1000,
                },
                &token,
            ),
        )
        .await
        .expect("body read exceeded deadline");
        if cancelled {
            assert!(matches!(result, Err(HttpxError::Cancelled)));
        } else {
            assert!(matches!(result, Err(HttpxError::Transport { .. })));
        }
        server.abort();
    }
}
