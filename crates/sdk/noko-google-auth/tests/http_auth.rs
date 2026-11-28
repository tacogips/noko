use bytes::Bytes;
use http::{Request, Response, StatusCode};
use noko_google_auth::{
    SecretString,
    error::AuthError,
    http_auth::{AuthHttpTransport, AuthMiddleware, AuthRequest, TokenProvider},
};
use noko_httpx::HttpxError;
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
};
use tokio_util::sync::CancellationToken;

type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
struct Provider {
    refreshable: bool,
    refreshes: AtomicUsize,
}
impl TokenProvider for Provider {
    fn token(&self, force: bool) -> Fut<'_, Result<SecretString, AuthError>> {
        Box::pin(async move {
            if force {
                self.refreshes.fetch_add(1, Ordering::SeqCst);
            }
            Ok(SecretString::new("token"))
        })
    }
    fn refreshable(&self) -> bool {
        self.refreshable
    }
}
struct Transport(AtomicUsize);
impl AuthHttpTransport for Transport {
    fn execute<'a>(
        &'a self,
        req: Request<Bytes>,
        _: &'a CancellationToken,
    ) -> Fut<'a, Result<Response<Vec<u8>>, HttpxError>> {
        Box::pin(async move {
            assert_eq!(req.headers()["authorization"], "Bearer token");
            let n = self.0.fetch_add(1, Ordering::SeqCst);
            let mut r = Response::new(Vec::new());
            *r.status_mut() = if n == 0 {
                StatusCode::UNAUTHORIZED
            } else {
                StatusCode::OK
            };
            Ok(r)
        })
    }
}
fn request() -> AuthRequest {
    AuthRequest {
        request: Request::new(Bytes::new()),
        safe_method: true,
        replayable_body: true,
        allow_auth_replay: true,
    }
}
#[tokio::test]
async fn refresh_once_only_when_eligible() {
    let p = Provider {
        refreshable: true,
        refreshes: AtomicUsize::new(0),
    };
    let m = AuthMiddleware {
        transport: Transport(AtomicUsize::new(0)),
    };
    assert_eq!(
        m.execute(request(), &p, &CancellationToken::new())
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    assert_eq!(p.refreshes.load(Ordering::SeqCst), 1);
    let p = Provider {
        refreshable: false,
        refreshes: AtomicUsize::new(0),
    };
    let m = AuthMiddleware {
        transport: Transport(AtomicUsize::new(0)),
    };
    assert!(matches!(
        m.execute(request(), &p, &CancellationToken::new()).await,
        Err(AuthError::AuthRequired)
    ));
    assert_eq!(m.transport.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn cancellation_interrupts_stalled_body() {
    use noko_google_auth::http_auth::HttpxAuthTransport;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (sent, ready) = tokio::sync::oneshot::channel();
    let (release, wait) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut data = [0; 2048];
        let _ = stream.read(&mut data).await.unwrap();
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
            .await
            .unwrap();
        sent.send(()).unwrap();
        let _ = wait.await;
    });
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let canceller = tokio::spawn(async move {
        ready.await.unwrap();
        tokio::time::sleep(Duration::from_millis(20)).await;
        trigger.cancel();
    });
    let transport = HttpxAuthTransport::new(1024);
    let request = Request::builder()
        .uri(format!("http://{addr}/"))
        .body(Bytes::new())
        .unwrap();
    let result = tokio::time::timeout(Duration::from_secs(2), transport.execute(request, &cancel))
        .await
        .unwrap();
    assert!(matches!(result, Err(HttpxError::Cancelled)));
    canceller.await.unwrap();
    let _ = release.send(());
    server.await.unwrap();
}

struct ResponseFailure(AtomicUsize);
impl AuthHttpTransport for ResponseFailure {
    fn execute<'a>(
        &'a self,
        _: Request<Bytes>,
        _: &'a CancellationToken,
    ) -> Fut<'a, Result<Response<Vec<u8>>, HttpxError>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Err(HttpxError::Transport {
                failure: noko_httpx::DispatchFailure {
                    stage: noko_httpx::Stage::Response,
                    last_stage: noko_httpx::Stage::Response,
                    bytes_written: false,
                    reused_conn: false,
                    status: None,
                },
                source: Box::new(std::io::Error::other("response failed")),
            })
        })
    }
}
#[tokio::test]
async fn response_stage_failure_never_retries() {
    let provider = Provider {
        refreshable: true,
        refreshes: AtomicUsize::new(0),
    };
    let middleware = AuthMiddleware {
        transport: ResponseFailure(AtomicUsize::new(0)),
    };
    assert!(matches!(
        middleware
            .execute(request(), &provider, &CancellationToken::new())
            .await,
        Err(AuthError::Transport(_))
    ));
    assert_eq!(middleware.transport.0.load(Ordering::SeqCst), 1);
}

struct Unauthorized(AtomicUsize);
impl AuthHttpTransport for Unauthorized {
    fn execute<'a>(
        &'a self,
        _: Request<Bytes>,
        _: &'a CancellationToken,
    ) -> Fut<'a, Result<Response<Vec<u8>>, HttpxError>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            let mut response = Response::new(vec![]);
            *response.status_mut() = StatusCode::UNAUTHORIZED;
            Ok(response)
        })
    }
}
#[tokio::test]
async fn unauthorized_replay_is_bounded_and_requires_policy() {
    for (replayable, allowed, expected_calls, expected_refreshes) in
        [(true, true, 2, 1), (false, true, 1, 0), (true, false, 1, 0)]
    {
        let provider = Provider {
            refreshable: true,
            refreshes: AtomicUsize::new(0),
        };
        let middleware = AuthMiddleware {
            transport: Unauthorized(AtomicUsize::new(0)),
        };
        let mut request = request();
        request.replayable_body = replayable;
        request.allow_auth_replay = allowed;
        assert!(matches!(
            middleware
                .execute(request, &provider, &CancellationToken::new())
                .await,
            Err(AuthError::AuthRequired)
        ));
        assert_eq!(
            middleware.transport.0.load(Ordering::SeqCst),
            expected_calls
        );
        assert_eq!(
            provider.refreshes.load(Ordering::SeqCst),
            expected_refreshes
        );
    }
}
