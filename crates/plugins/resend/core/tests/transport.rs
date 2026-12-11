#![forbid(unsafe_code)]

use bytes::Bytes;
use http::{Method, Request, StatusCode};
use noko_plugin_resend_core::transport::{
    ExecuteError, Network, execute, execute_on, execute_read_once, redirect_policy,
};
use tokio_util::sync::CancellationToken;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

async fn execute_fixture(
    request: Request<Bytes>,
) -> Result<noko_plugin_resend_core::transport::Response, ExecuteError> {
    execute_on(
        Network::LoopbackFixture,
        request,
        &CancellationToken::new(),
        1024,
    )
    .await
}

#[tokio::test]
async fn production_dispatch_never_connects_to_a_non_public_address() {
    let server = MockServer::start().await;
    Mock::given(path("/"))
        .respond_with(ResponseTemplate::new(200))
        .mount(&server)
        .await;
    // Only an exact literal loopback origin is approved (the documented
    // `RESEND_BASE_URL` local-mock contract); a host name never is.
    let named = server.uri().replace("127.0.0.1", "localhost");
    for method in [Method::GET, Method::POST] {
        let request = Request::builder()
            .method(method)
            .uri(named.as_str())
            .header("authorization", "Bearer fixture")
            .body(Bytes::new())
            .unwrap();
        assert!(matches!(
            execute(request, &CancellationToken::new(), 1024).await,
            Err(ExecuteError::Transport)
        ));
    }
    let request = Request::builder()
        .method(Method::GET)
        .uri(named.as_str())
        .body(Bytes::new())
        .unwrap();
    assert!(
        execute_read_once(request, &CancellationToken::new(), 1024)
            .await
            .is_err()
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn fixture_network_does_not_open_other_private_ranges() {
    let request = Request::builder()
        .method(Method::GET)
        .uri("http://10.255.255.1/")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        execute_fixture(request).await,
        Err(ExecuteError::Transport)
    ));
}

#[tokio::test]
async fn nonretryable_mutations_dispatch_once_on_server_error() {
    for method in [Method::DELETE, Method::POST, Method::PATCH, Method::PUT] {
        for keyed in [false, true] {
            if keyed && method != Method::DELETE {
                continue;
            }
            let server = MockServer::start().await;
            Mock::given(path("/"))
                .respond_with(ResponseTemplate::new(500))
                .mount(&server)
                .await;
            let mut request = Request::builder().method(method.clone()).uri(server.uri());
            if keyed {
                request = request.header("idempotency-key", "example");
            }
            let result = execute_fixture(request.body(Bytes::from_static(b"body")).unwrap())
                .await
                .unwrap();
            assert_eq!(result.status, StatusCode::INTERNAL_SERVER_ERROR);
            assert_eq!(server.received_requests().await.unwrap().len(), 1);
        }
    }
}

#[tokio::test]
async fn every_mutation_refuses_307_and_308() {
    for method in [Method::DELETE, Method::POST, Method::PATCH, Method::PUT] {
        for status in [307, 308] {
            for keyed in [false, true] {
                let server = MockServer::start().await;
                Mock::given(path("/"))
                    .respond_with(ResponseTemplate::new(status).insert_header("location", "/next"))
                    .mount(&server)
                    .await;
                let mut request = Request::builder().method(method.clone()).uri(server.uri());
                if keyed {
                    request = request.header("idempotency-key", "example");
                }
                assert!(matches!(
                    execute_fixture(request.body(Bytes::new()).unwrap()).await,
                    Err(ExecuteError::RedirectRefused)
                ));
                assert_eq!(server.received_requests().await.unwrap().len(), 1);
            }
        }
    }
}

#[test]
fn redirect_guard_keeps_credentials_only_on_the_resend_origin() {
    use noko_httpx::{RedirectDecision, RedirectRequest, evaluate_redirect};
    let mut headers = http::HeaderMap::new();
    for name in ["authorization", "proxy-authorization", "cookie", "referer"] {
        headers.insert(
            http::header::HeaderName::from_static(name),
            "secret".parse().unwrap(),
        );
    }
    let decide = |origin: &str, target: &str| {
        evaluate_redirect(
            &redirect_policy(&Method::GET),
            &RedirectRequest {
                origin: &url::Url::parse(origin).unwrap(),
                target: &url::Url::parse(target).unwrap(),
                status: StatusCode::TEMPORARY_REDIRECT,
                carries_body: false,
                hop_count: 0,
                headers: &headers,
            },
        )
    };
    let api = "https://api.resend.com/start";
    let RedirectDecision::Follow(kept) = decide(api, "https://api.resend.com/next") else {
        panic!("same-origin redirect unexpectedly refused");
    };
    assert!(kept.contains_key("authorization"));
    for (origin, target) in [
        (api, "http://api.resend.com/path"),
        (api, "https://user@api.resend.com/path"),
        (api, "https://other.example/path"),
        (api, "https://api.resend.com.other.example/path"),
        (api, "https://api.resend.com:8443/path"),
        // The allowlist applies even when a custom origin redirects to itself.
        ("https://example.com/start", "https://example.com/next"),
        // An allowlisted target is still refused from a different origin.
        ("https://example.com/start", "https://api.resend.com/next"),
    ] {
        assert!(
            matches!(decide(origin, target), RedirectDecision::Refuse(_)),
            "{origin} -> {target}"
        );
    }
}

#[tokio::test]
async fn eligible_requests_retry_at_most_three_times_on_original_url() {
    for method in [Method::GET, Method::POST, Method::PATCH, Method::PUT] {
        let server = MockServer::start().await;
        Mock::given(path("/original"))
            .respond_with(ResponseTemplate::new(503))
            .mount(&server)
            .await;
        let request = Request::builder()
            .method(method.clone())
            .uri(format!("{}/original", server.uri()))
            .header("idempotency-key", "same-key")
            .body(Bytes::from_static(b"body"))
            .unwrap();
        let result = execute_fixture(request).await.unwrap();
        assert_eq!(result.status, StatusCode::SERVICE_UNAVAILABLE);
        let received = server.received_requests().await.unwrap();
        assert_eq!(received.len(), 3);
        assert!(
            received
                .iter()
                .all(|request| request.url.path() == "/original")
        );
    }
}

#[tokio::test]
async fn url_userinfo_is_rejected_before_dispatch() {
    let request = Request::builder()
        .method(Method::GET)
        .uri("http://user@127.0.0.1:1/")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        execute(request, &CancellationToken::new(), 1024).await,
        Err(ExecuteError::InvalidRequest)
    ));
}

#[tokio::test]
async fn redirects_cannot_dial_other_loopback_origins() {
    let forbidden = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = MockServer::start().await;
    Mock::given(path("/"))
        .respond_with(ResponseTemplate::new(302).insert_header(
            "location",
            format!("https://{}/", forbidden.local_addr().unwrap()),
        ))
        .mount(&server)
        .await;
    let request = Request::get(server.uri()).body(Bytes::new()).unwrap();
    // The approved mock origin may answer, but its redirect is never followed.
    assert!(matches!(
        execute(request, &CancellationToken::new(), 1024).await,
        Err(ExecuteError::Transport | ExecuteError::RedirectRefused)
    ));
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(100), forbidden.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn stalled_headers_and_body_obey_deadline() {
    use noko_plugin_resend_core::transport::execute_on_with_timeout;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    for body in [false, true] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert!(socket.read(&mut buf).await.unwrap() > 0);
            if body {
                socket
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\na")
                    .await
                    .unwrap();
            }
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        });
        let request = Request::get(format!("http://{address}/"))
            .body(Bytes::new())
            .unwrap();
        let result = execute_on_with_timeout(
            Network::LoopbackFixture,
            request,
            &CancellationToken::new(),
            1024,
            std::time::Duration::from_millis(80),
        )
        .await;
        assert!(result.is_err());
        server.await.unwrap();
    }
}

#[tokio::test]
async fn other_loopback_literals_are_not_approved() {
    let request = Request::get("http://127.0.0.2:1/")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        execute(request, &CancellationToken::new(), 1024).await,
        Err(ExecuteError::Transport)
    ));
}
