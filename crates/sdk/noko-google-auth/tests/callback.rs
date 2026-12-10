use noko_google_auth::callback::{CallbackResult, validate_callback};
use noko_oauth::{CallbackRequest, QueryItem};

fn request(fields: &[(&str, &str)]) -> CallbackRequest {
    CallbackRequest {
        target: "/callback?query".into(),
        query: fields
            .iter()
            .map(|(key, value)| QueryItem {
                key: (*key).into(),
                value: Some((*value).into()),
            })
            .collect(),
    }
}
#[test]
fn scope_and_hosted_domain_validation() {
    assert_eq!(
        validate_callback(
            &request(&[
                ("state", "expected"),
                ("code", "abc"),
                ("scope", "one two"),
                ("hd", "example.invalid")
            ]),
            "/callback",
            "expected"
        )
        .unwrap(),
        CallbackResult::Code("abc".into())
    );
    for key in ["state", "code", "hd"] {
        for bad in ["a b", "a\nb"] {
            let fields = match key {
                "state" => vec![("state", bad), ("code", "abc")],
                "code" => vec![("state", "expected"), ("code", bad)],
                _ => vec![("state", "expected"), ("code", "abc"), ("hd", bad)],
            };
            assert!(validate_callback(&request(&fields), "/callback", "expected").is_err());
        }
    }
}
#[test]
fn callback_accepts_expected_code_and_rejects_untrusted_values() {
    assert_eq!(
        validate_callback(
            &request(&[("state", "expected"), ("code", "abc")]),
            "/callback",
            "expected"
        )
        .unwrap(),
        CallbackResult::Code("abc".into())
    );
    for fields in [
        vec![("state", "expected"), ("code", "é")],
        vec![
            ("state", "expected"),
            ("code", "abc"),
            ("state", "expected"),
        ],
        vec![
            ("state", "expected"),
            ("code", "abc"),
            ("iss", "https://evil.example"),
        ],
        vec![("state", "expected"), ("code", "abc"), ("error", "denied")],
    ] {
        assert!(validate_callback(&request(&fields), "/callback", "expected").is_err());
    }
}

#[tokio::test]
async fn invalid_probe_limit_responses_are_400() {
    use noko_google_auth::{callback::CallbackServer, error::CallbackError};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;
    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .await
    });
    for index in 0..32 {
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let target = if index == 0 {
            "/callback?state=expected&code=%C2%80"
        } else {
            "/other?state=expected&code=x"
        };
        stream
            .write_all(format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes())
            .await
            .unwrap();
        let mut response = Vec::new();
        stream.read_to_end(&mut response).await.unwrap();
        assert!(response.starts_with(b"HTTP/1.1 400"));
    }
    assert!(matches!(
        worker.await.unwrap(),
        Err(CallbackError::TooManyProbes)
    ));
}

#[tokio::test]
async fn invalid_non_ascii_probe_then_valid_callback_succeeds() {
    use noko_google_auth::callback::CallbackServer;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;

    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let address = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(5),
                CancellationToken::new(),
            )
            .await
    });
    for (target, status) in [
        (
            "/callback?state=expected&code=%C2%80",
            b"HTTP/1.1 400".as_slice(),
        ),
        (
            "/callback?state=expected&code=valid-code-123&iss=https%3A%2F%2Faccounts.google.com",
            b"HTTP/1.1 200".as_slice(),
        ),
    ] {
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        stream
            .write_all(format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n").as_bytes())
            .await
            .unwrap();
        let mut response = Vec::new();
        stream.read_to_end(&mut response).await.unwrap();
        assert!(
            response.starts_with(status),
            "{}",
            String::from_utf8_lossy(&response)
        );
    }
    assert_eq!(
        worker.await.unwrap().unwrap(),
        CallbackResult::Code("valid-code-123".into())
    );
}

#[tokio::test]
async fn closed_preconnect_then_multi_scope_callback() {
    use noko_google_auth::callback::CallbackServer;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;
    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(3),
                CancellationToken::new(),
            )
            .await
    });
    drop(tokio::net::TcpStream::connect(addr).await.unwrap());
    let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    stream.write_all(b"GET /callback?state=expected&code=abc&scope=one%20two&hd=example.invalid HTTP/1.1\r\nHost: localhost\r\n\r\n").await.unwrap();
    let mut response = Vec::new();
    stream.read_to_end(&mut response).await.unwrap();
    assert!(response.starts_with(b"HTTP/1.1 200"));
    assert_eq!(
        worker.await.unwrap().unwrap(),
        CallbackResult::Code("abc".into())
    );
}

#[tokio::test]
async fn reset_preconnect_write_failure_does_not_abort_callback() {
    use noko_google_auth::callback::CallbackServer;
    use noko_oauth::{LoopbackConfig, LoopbackListener};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;

    async fn reset_before_accept(addr: std::net::SocketAddr) {
        let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        // An abortive close is needed to force a response write failure.
        #[allow(deprecated)]
        stream.set_linger(Some(Duration::ZERO)).unwrap();
        drop(stream);
    }

    // Confirm this platform's reset fixture actually makes the 400 write fail.
    let listener = LoopbackListener::bind(LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes: 16_384,
    })
    .await
    .unwrap();
    reset_before_accept(listener.local_addr().unwrap()).await;
    let (conn, request) = listener
        .accept_once(
            &noko_clock::SystemClock,
            Duration::from_secs(3),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert!(request.is_err());
    assert!(
        conn.respond(400, "text/plain", "Invalid authentication callback.")
            .await
            .is_err()
    );

    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    reset_before_accept(addr).await;
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_secs(3),
                CancellationToken::new(),
            )
            .await
    });
    let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    stream
        .write_all(b"GET /callback?state=expected&code=abc HTTP/1.1\r\nHost: localhost\r\n\r\n")
        .await
        .unwrap();
    let mut response = Vec::new();
    stream.read_to_end(&mut response).await.unwrap();
    assert!(response.starts_with(b"HTTP/1.1 200"));
    assert_eq!(
        worker.await.unwrap().unwrap(),
        CallbackResult::Code("abc".into())
    );
}

#[tokio::test]
async fn invalid_probes_share_one_deadline() {
    use noko_google_auth::callback::CallbackServer;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio_util::sync::CancellationToken;
    let server = CallbackServer::bind("127.0.0.1".into(), 0, "/callback".into(), "expected".into())
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        server
            .accept(
                &noko_clock::SystemClock,
                Duration::from_millis(600),
                CancellationToken::new(),
            )
            .await
    });
    tokio::time::sleep(Duration::from_millis(350)).await;
    let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
    stream
        .write_all(b"GET /bad HTTP/1.1\r\nHost: localhost\r\n\r\n")
        .await
        .unwrap();
    let mut response = Vec::new();
    stream.read_to_end(&mut response).await.unwrap();
    assert!(response.starts_with(b"HTTP/1.1 400"));
    assert!(
        tokio::time::timeout(Duration::from_millis(450), worker)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
}
