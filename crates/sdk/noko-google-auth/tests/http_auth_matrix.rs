use bytes::Bytes;
use http::{Request, Response, StatusCode};
use noko_google_auth::{
    SecretString,
    client_config::ValidatedRedirectUri,
    error::AuthError,
    http_auth::{
        AuthHttpTransport, AuthMiddleware, AuthRequest, HttpxAuthTransport, TokenProvider,
    },
};
use noko_httpx::{DispatchFailure, HttpxError, Stage};
use proptest::prelude::*;
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
};
use tokio_util::sync::CancellationToken;

type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
struct Provider(AtomicUsize);
impl TokenProvider for Provider {
    fn token(&self, force: bool) -> Fut<'_, Result<SecretString, AuthError>> {
        Box::pin(async move {
            if force {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(SecretString::new("second"))
            } else {
                Ok(SecretString::new("first"))
            }
        })
    }
    fn refreshable(&self) -> bool {
        true
    }
}
struct Failure {
    stage: Stage,
    written: bool,
    calls: AtomicUsize,
}
impl AuthHttpTransport for Failure {
    fn execute<'a>(
        &'a self,
        _: Request<Bytes>,
        _: &'a CancellationToken,
    ) -> Fut<'a, Result<Response<Vec<u8>>, HttpxError>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Err(HttpxError::Transport {
                failure: DispatchFailure {
                    stage: self.stage,
                    last_stage: self.stage,
                    bytes_written: self.written,
                    reused_conn: false,
                    status: None,
                },
                source: Box::new(std::io::Error::other("test")),
            })
        })
    }
}
fn request(safe: bool, uri: &str) -> AuthRequest {
    AuthRequest {
        request: Request::builder().uri(uri).body(Bytes::new()).unwrap(),
        safe_method: safe,
        replayable_body: true,
        allow_auth_replay: true,
    }
}

proptest! {
    #[test]
    fn write_retry_matrix(index in 0usize..7, written: bool, safe: bool) {
        let stages = [Stage::None,Stage::Dns,Stage::Connect,Stage::Tls,Stage::RequestWriting,Stage::RequestWritten,Stage::Response];
        let stage = stages[index];
        let transport = Failure { stage, written, calls: AtomicUsize::new(0) };
        let middleware = AuthMiddleware { transport };
        let provider = Provider(AtomicUsize::new(0));
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let result = runtime.block_on(middleware.execute(request(safe, "http://example.test"), &provider, &CancellationToken::new()));
        let expected = if !written && safe && stage != Stage::Response {2} else {1};
        prop_assert_eq!(middleware.transport.calls.load(Ordering::SeqCst), expected);
        if written { prop_assert!(matches!(result, Err(AuthError::UnknownOutcome))); }
    }
    #[test]
    fn redirects_reject_generated_unsafe_parts(fragment in "[a-zA-Z0-9]{0,32}") {
        let invalid = [format!("https://example.test/%{fragment}"), format!("https://user@example.test/{fragment}"), format!("https://example.test/?{fragment}"), format!("https://example.test/#{fragment}"), format!("https://example.test:0/{fragment}"), format!("https://example.test/{}", "a".repeat(2049)), format!("https://example.test/{fragment}é")];
        for value in invalid { prop_assert!(ValidatedRedirectUri::parse(&value).is_err()); }
    }
}

#[tokio::test]
async fn live_authentication_replay_and_redirect_refusal() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let mut headers = Vec::new();
        for response in ["401 Unauthorized", "200 OK", "302 Found"] {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0; 4096];
            let n = stream.read(&mut buf).await.unwrap();
            headers.push(
                String::from_utf8(buf[..n].to_vec())
                    .unwrap()
                    .to_ascii_lowercase(),
            );
            stream.write_all(format!("HTTP/1.1 {response}\r\nContent-Length: 0\r\nConnection: close\r\nLocation: /elsewhere\r\n\r\n").as_bytes()).await.unwrap();
        }
        headers
    });
    let provider = Provider(AtomicUsize::new(0));
    let middleware = AuthMiddleware {
        transport: HttpxAuthTransport::new(1024),
    };
    let uri = format!("http://{address}/");
    assert_eq!(
        middleware
            .execute(request(true, &uri), &provider, &CancellationToken::new())
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 1);
    assert!(matches!(
        middleware
            .execute(request(true, &uri), &provider, &CancellationToken::new())
            .await,
        Err(AuthError::RedirectRefused)
    ));
    let headers = server.await.unwrap();
    assert!(headers[0].contains("authorization: bearer first"));
    assert!(headers[1].contains("authorization: bearer second"));
    assert_eq!(headers.len(), 3);
}

#[tokio::test]
async fn wiremock_bearer_refresh_and_redirect() {
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method},
    };
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(header("authorization", "Bearer first"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(header("authorization", "Bearer second"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    let provider = Provider(AtomicUsize::new(0));
    let middleware = AuthMiddleware {
        transport: HttpxAuthTransport::new(1024),
    };
    assert_eq!(
        middleware
            .execute(
                request(true, &server.uri()),
                &provider,
                &CancellationToken::new()
            )
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    assert_eq!(provider.0.load(Ordering::SeqCst), 1);
    server.verify().await;
    let redirect = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/other"))
        .expect(1)
        .mount(&redirect)
        .await;
    assert!(matches!(
        middleware
            .execute(
                request(true, &redirect.uri()),
                &provider,
                &CancellationToken::new()
            )
            .await,
        Err(AuthError::RedirectRefused)
    ));
    assert_eq!(provider.0.load(Ordering::SeqCst), 1);
    redirect.verify().await;
}

#[tokio::test]
async fn middleware_cancels_stalled_body_without_retry_or_refresh() {
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (ready, response_ready) = tokio::sync::oneshot::channel();
    let (release, finish) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut buf = [0u8; 4096];
        let _ = stream.read(&mut buf).await.unwrap();
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
            .await
            .unwrap();
        ready.send(()).unwrap();
        let _ = finish.await;
        assert!(
            tokio::time::timeout(Duration::from_millis(100), listener.accept())
                .await
                .is_err()
        );
    });
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let canceller = tokio::spawn(async move {
        response_ready.await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        trigger.cancel();
    });
    let provider = Provider(AtomicUsize::new(0));
    let middleware = AuthMiddleware {
        transport: HttpxAuthTransport::new(1024),
    };
    let result = tokio::time::timeout(
        Duration::from_secs(2),
        middleware.execute(
            request(true, &format!("http://{address}/")),
            &provider,
            &cancel,
        ),
    )
    .await
    .unwrap();
    assert!(matches!(result, Err(AuthError::Cancelled)));
    assert_eq!(provider.0.load(Ordering::SeqCst), 0);
    canceller.await.unwrap();
    release.send(()).unwrap();
    server.await.unwrap();
}
