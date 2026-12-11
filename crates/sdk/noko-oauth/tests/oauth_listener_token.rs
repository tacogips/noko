use noko_clock::SystemClock;
use noko_oauth::*;
use noko_tool_kit::{EnvMap, ProgressWriter};
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
};
use tokio_util::sync::CancellationToken;

async fn server(
    response: String,
    stall: bool,
) -> (String, oneshot::Receiver<()>, tokio::task::JoinHandle<()>) {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = server.local_addr().unwrap();
    let (tx, rx) = oneshot::channel();
    let task = tokio::spawn(async move {
        let (mut socket, _) = server.accept().await.unwrap();
        let mut buf = [0; 4096];
        let _ = socket.read(&mut buf).await;
        socket.write_all(response.as_bytes()).await.unwrap();
        let _ = tx.send(());
        if stall {
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
    });
    (format!("http://{address}/token"), rx, task)
}
fn request(url: String) -> TokenRequest {
    TokenRequest {
        url,
        form: vec![("code".into(), "secret-value".into())],
        accept_json: true,
    }
}
#[tokio::test]
async fn redirects_refused_before_stalled_body() {
    for status in [300, 302, 304] {
        let (url, _, task) = server(
            format!("HTTP/1.1 {status} Redirect\r\nContent-Length: 64\r\nLocation: /other\r\n\r\n"),
            true,
        )
        .await;
        let result = tokio::time::timeout(
            Duration::from_secs(1),
            HttpxOAuthTransport::new().post_form(request(url), CancellationToken::new()),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(OAuthError::RedirectRefused)));
        task.abort();
    }
}
#[tokio::test]
async fn stalled_body_cancels() {
    let (url, ready, task) =
        server("HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n".into(), true).await;
    let token = CancellationToken::new();
    let cancel = token.clone();
    let call = tokio::spawn(async move {
        HttpxOAuthTransport::new()
            .post_form(request(url), token)
            .await
    });
    ready.await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    cancel.cancel();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(1), call)
            .await
            .unwrap()
            .unwrap(),
        Err(OAuthError::Cancelled)
    ));
    task.abort();
}
#[tokio::test]
async fn loopback_replies_to_invalid_request() {
    assert!(
        LoopbackListener::bind(LoopbackConfig {
            host: "localhost".into(),
            port: 0,
            allow_non_loopback: false,
            max_request_bytes: 100
        })
        .await
        .is_err()
    );
    let listener = LoopbackListener::bind(LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 1024,
    })
    .await
    .unwrap()
    .with_callback_path("/");
    let addr = listener.local_addr().unwrap();
    let client = tokio::spawn(async move {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        stream.write_all(b"POST / HTTP/1.1\r\n\r\n").await.unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).await.unwrap();
        response
    });
    let (conn, result) = listener
        .accept_once(
            &SystemClock,
            Duration::from_secs(2),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(matches!(result, Err(RequestError::UnsupportedMethod)));
    conn.respond(400, "text/plain", "bad").await.unwrap();
    assert!(client.await.unwrap().contains("Connection: close"));
}
#[derive(Default)]
struct Progress(std::sync::Mutex<String>);
impl ProgressWriter for Progress {
    fn write_progress(&self, value: &str) {
        self.0.lock().unwrap().push_str(value);
    }
}
#[tokio::test]
async fn no_open_and_process_cancel() {
    let mut progress = Progress::default();
    let opener = PlatformBrowserOpener {
        spawner: TokioProcessSpawner,
        clock: Box::new(SystemClock),
    };
    opener
        .present(
            "https://example.test/",
            &EnvMap::new(),
            true,
            &mut progress,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(*progress.0.lock().unwrap(), "https://example.test/\n");
    assert!(
        opener
            .present(
                "javascript:alert(1)",
                &EnvMap::new(),
                true,
                &mut progress,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    let cancel = CancellationToken::new();
    let other = cancel.clone();
    let clock = Arc::new(SystemClock);
    let task = tokio::spawn(async move {
        TokioProcessSpawner
            .spawn_and_detach(
                "/bin/sleep",
                &["5".into()],
                &EnvMap::new(),
                clock.as_ref(),
                other,
            )
            .await
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    cancel.cancel();
    assert!(matches!(task.await.unwrap(), Err(OAuthError::Cancelled)));
}

#[tokio::test]
async fn success_and_body_limit() {
    let (url, _, task) = server(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".into(),
        false,
    )
    .await;
    assert_eq!(
        HttpxOAuthTransport::new()
            .post_form(request(url), CancellationToken::new())
            .await
            .unwrap()
            .body,
        b"ok"
    );
    task.await.unwrap();
    let content = "x".repeat(1_048_577);
    let (url, _, task) = server(
        format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{content}",
            content.len()
        ),
        false,
    )
    .await;
    assert!(matches!(
        HttpxOAuthTransport::new()
            .post_form(request(url), CancellationToken::new())
            .await,
        Err(OAuthError::ResponseTooLarge)
    ));
    task.await.unwrap();
}
struct ErrorTransport;
impl HttpTransport for ErrorTransport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>,
    > {
        Box::pin(async move {
            let message = format!("{}{}", "x".repeat(497), request.form[0].1);
            Err(OAuthError::Transport(message))
        })
    }
}
#[tokio::test]
async fn redaction_precedes_truncation() {
    let err = post_form(
        &ErrorTransport,
        request("http://example.test".into()),
        CancellationToken::new(),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(!err.contains("secret-value"));
    assert!(!err.contains("sec"));
    assert!(err.contains("[RE"));
}
#[tokio::test]
async fn launcher_detaches_after_grace() {
    let marker = format!("/tmp/noko-oauth-detach-{}", std::process::id());
    let command = format!("sleep 1; printf done > {marker}");
    TokioProcessSpawner
        .spawn_and_detach(
            "/bin/sh",
            &["-c".into(), command],
            &EnvMap::new(),
            &SystemClock,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert_eq!(std::fs::read_to_string(&marker).unwrap(), "done");
    std::fs::remove_file(marker).unwrap();
    TokioProcessSpawner
        .spawn_and_detach(
            "/bin/sh",
            &["-c".into(), "exit 0".into()],
            &EnvMap::new(),
            &SystemClock,
            CancellationToken::new(),
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn listener_boundaries() {
    for host in ["localhost", "192.0.2.1", "::1%lo0"] {
        assert!(
            LoopbackListener::bind(LoopbackConfig {
                host: host.into(),
                port: 0,
                allow_non_loopback: false,
                max_request_bytes: 16
            })
            .await
            .is_err()
        );
    }
    let ipv6 = LoopbackListener::bind(LoopbackConfig {
        host: "::1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 16,
    })
    .await;
    assert!(ipv6.is_ok());
    let listener = LoopbackListener::bind(LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 16,
    })
    .await
    .unwrap()
    .with_callback_path("/long/path");
    let addr = listener.local_addr().unwrap();
    let client = tokio::spawn(async move {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        stream
            .write_all(b"GET /long/path HTTP/1.1\r\n\r\n")
            .await
            .unwrap();
    });
    let (_, req) = listener
        .accept_once(
            &SystemClock,
            Duration::from_secs(1),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(matches!(req, Err(RequestError::HeadTooLarge)));
    client.await.unwrap();
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        listener
            .accept_once(&SystemClock, Duration::from_secs(1), cancel)
            .await,
        Err(OAuthError::Cancelled)
    ));
    assert!(matches!(
        listener
            .accept_once(
                &SystemClock,
                Duration::from_millis(10),
                CancellationToken::new()
            )
            .await,
        Err(OAuthError::Io(_))
    ));
}
#[tokio::test]
async fn cancellation_kills_launcher() {
    let marker = format!("/tmp/noko-oauth-pid-{}", std::process::id());
    let command = format!("printf '%s' $$ > {marker}; exec /bin/sleep 5");
    let cancel = CancellationToken::new();
    let caller = cancel.clone();
    let launch = tokio::spawn(async move {
        TokioProcessSpawner
            .spawn_and_detach(
                "/bin/sh",
                &["-c".into(), command],
                &EnvMap::new(),
                &SystemClock,
                caller,
            )
            .await
    });
    let pid = tokio::time::timeout(Duration::from_millis(400), async {
        loop {
            if let Ok(pid) = std::fs::read_to_string(&marker) {
                break pid;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    cancel.cancel();
    assert!(matches!(launch.await.unwrap(), Err(OAuthError::Cancelled)));
    let status = tokio::process::Command::new("/bin/sh")
        .args(["-c", &format!("kill -0 {pid} 2>/dev/null")])
        .status()
        .await
        .unwrap();
    assert!(!status.success());
    std::fs::remove_file(marker).unwrap();
}

#[tokio::test]
async fn redirects_never_issue_second_request() {
    for status in [300, 302, 304] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut data = [0; 4096];
            let _ = socket.read(&mut data).await.unwrap();
            socket.write_all(format!("HTTP/1.1 {status} Redirect\r\nLocation: /follow\r\nContent-Length: 20\r\n\r\n").as_bytes()).await.unwrap();
            tokio::time::timeout(Duration::from_millis(150), listener.accept())
                .await
                .is_err()
        });
        let result = HttpxOAuthTransport::new()
            .post_form(
                request(format!("http://{addr}/token")),
                CancellationToken::new(),
            )
            .await;
        assert!(matches!(result, Err(OAuthError::RedirectRefused)));
        assert!(server.await.unwrap());
    }
}
struct JsonErrorTransport;
impl HttpTransport for JsonErrorTransport {
    fn post_form<'a>(
        &'a self,
        _: TokenRequest,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>,
    > {
        Box::pin(async {
            Ok(TokenResponse { status: 400, body: br#"{"code":"code-value","code_verifier":"verifier-value","refresh_token":"refresh-value","client_secret":"client-value","access_token":"access-value"}"#.to_vec() })
        })
    }
}
#[tokio::test]
async fn error_json_secrets_are_redacted() {
    let err = post_form(
        &JsonErrorTransport,
        request("http://example.test".into()),
        CancellationToken::new(),
    )
    .await
    .unwrap_err()
    .to_string();
    for secret in [
        "code-value",
        "verifier-value",
        "refresh-value",
        "client-value",
        "access-value",
    ] {
        assert!(!err.contains(secret));
    }
    assert!(err.contains("[REDACTED]"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn browser_uses_explicit_environment() {
    struct Spy(Arc<std::sync::Mutex<Vec<EnvMap>>>);
    impl ProcessSpawner for Spy {
        fn spawn_and_detach<'a>(
            &'a self,
            _: &'a str,
            _: &'a [String],
            env: &'a EnvMap,
            _: &'a dyn noko_clock::Clock,
            _: CancellationToken,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<(), OAuthError>> + Send + 'a>>
        {
            Box::pin(async move {
                self.0.lock().unwrap().push(env.clone());
                Ok(())
            })
        }
    }
    let calls = Arc::new(std::sync::Mutex::new(Vec::new()));
    let opener = PlatformBrowserOpener {
        spawner: Spy(calls.clone()),
        clock: Box::new(SystemClock),
    };
    let mut progress = Progress::default();
    let env = EnvMap::new();
    opener
        .present(
            "https://example.test/",
            &env,
            true,
            &mut progress,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(calls.lock().unwrap().is_empty());
    opener
        .present(
            "https://example.test/",
            &env,
            false,
            &mut progress,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(*calls.lock().unwrap(), vec![env]);
}

#[tokio::test]
async fn cancellation_never_retries() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (tx, rx) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut data = [0; 4096];
        let _ = socket.read(&mut data).await.unwrap();
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n")
            .await
            .unwrap();
        let _ = tx.send(());
        tokio::time::timeout(Duration::from_millis(300), listener.accept())
            .await
            .is_err()
    });
    let token = CancellationToken::new();
    let cancel = token.clone();
    let task = tokio::spawn(async move {
        HttpxOAuthTransport::new()
            .post_form(request(format!("http://{addr}/token")), token)
            .await
    });
    rx.await.unwrap();
    tokio::time::sleep(Duration::from_millis(20)).await;
    cancel.cancel();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(1), task)
            .await
            .unwrap()
            .unwrap(),
        Err(OAuthError::Cancelled)
    ));
    assert!(server.await.unwrap());
}
#[tokio::test]
async fn invalid_http_version_is_rejected() {
    let listener = LoopbackListener::bind(LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 128,
    })
    .await
    .unwrap()
    .with_callback_path("/");
    let addr = listener.local_addr().unwrap();
    let client = tokio::spawn(async move {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        stream.write_all(b"GET / HTTP/2\r\n\r\n").await.unwrap();
    });
    let (_, req) = listener
        .accept_once(
            &SystemClock,
            Duration::from_secs(1),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(matches!(req, Err(RequestError::UnsupportedVersion)));
    client.await.unwrap();
}
#[tokio::test]
async fn whitespace_secret_is_scrubbed() {
    let request = TokenRequest {
        url: "http://example.test".into(),
        form: vec![("code".into(), "   ".into())],
        accept_json: false,
    };
    let err = post_form(&ErrorTransport, request, CancellationToken::new())
        .await
        .unwrap_err()
        .to_string();
    assert!(err.contains("[RE"));
    assert!(!err.contains("   "));
}

struct RevisionErrorTransport(Result<TokenResponse, OAuthError>);
impl HttpTransport for RevisionErrorTransport {
    fn post_form<'a>(
        &'a self,
        _: TokenRequest,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>,
    > {
        Box::pin(async move {
            match &self.0 {
                Ok(response) => Ok(response.clone()),
                Err(OAuthError::Transport(message)) => Err(OAuthError::Transport(message.clone())),
                _ => unreachable!(),
            }
        })
    }
}

#[tokio::test]
async fn escaped_json_secrets_are_redacted_before_excerpt() {
    let body = br#"{"code":"4\/0AXsecret","refresh_token":"1\/\/0refresh","access_token":"ya29.a\u002fb","client_secret":"sec\"ret","code_verifier":"ver\\ifier","nested":{"access_token":"tab\tsecret"},"error_description":"echo 4\/0AXsecret and tab\tsecret"}"#;
    let err = post_form(
        &RevisionErrorTransport(Ok(TokenResponse {
            status: 400,
            body: body.to_vec(),
        })),
        request("http://example.test".into()),
        CancellationToken::new(),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(err.contains("[REDACTED]"));
    for secret in [
        "4/0AXsecret",
        "4\\/0AXsecret",
        "1\\/\\/0refresh",
        "ya29.a",
        "sec\\\"ret",
        "ver\\\\ifier",
        "tab\\tsecret",
    ] {
        assert!(!err.contains(secret), "leaked {secret}");
    }
    let boundary = format!(
        "{{\"description\":\"{}4\\/0AXsecret\",\"code\":\"4\\/0AXsecret\"}}",
        "x".repeat(475)
    );
    let err = post_form(
        &RevisionErrorTransport(Ok(TokenResponse {
            status: 400,
            body: boundary.into_bytes(),
        })),
        request("http://example.test".into()),
        CancellationToken::new(),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(!err.contains("4/0AX"));
    assert!(!err.contains("4\\/0AX"));
}

#[tokio::test]
async fn percent_encoded_form_secrets_are_redacted() {
    let request = TokenRequest {
        url: "http://example.test".into(),
        form: vec![("code".into(), "4/0AX4XfWhSecret".into())],
        accept_json: false,
    };
    for response in [
        Ok(TokenResponse {
            status: 400,
            body: b"bad code=4%2F0AX4XfWhSecret".to_vec(),
        }),
        Err(OAuthError::Transport("bad code=4%2F0AX4XfWhSecret".into())),
    ] {
        let err = post_form(
            &RevisionErrorTransport(response),
            request.clone(),
            CancellationToken::new(),
        )
        .await
        .unwrap_err()
        .to_string();
        assert!(err.contains("[REDACTED]"));
        assert!(!err.contains("4%2F0AX"));
    }
}
