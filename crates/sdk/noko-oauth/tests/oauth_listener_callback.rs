//! Callback listener behaviour in the presence of unrelated browser traffic.

use noko_clock::SystemClock;
use noko_oauth::*;
use std::{net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};
use tokio_util::sync::CancellationToken;

const DEADLINE: Duration = Duration::from_secs(5);
const CALLBACK: &str = "/callback?state=s&code=c";

async fn bind(path: Option<&str>, max_request_bytes: usize) -> (LoopbackListener, SocketAddr) {
    let listener = LoopbackListener::bind(LoopbackConfig {
        host: "127.0.0.1".into(),
        port: 0,
        allow_non_loopback: false,
        max_request_bytes,
    })
    .await
    .unwrap();
    let listener = match path {
        Some(path) => listener.with_callback_path(path),
        None => listener,
    };
    let address = listener.local_addr().unwrap();
    (listener, address)
}

async fn send(address: SocketAddr, bytes: &[u8]) -> TcpStream {
    let mut stream = TcpStream::connect(address).await.unwrap();
    stream.write_all(bytes).await.unwrap();
    stream
}

async fn get(address: SocketAddr, target: &str) -> TcpStream {
    let request = format!("GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n");
    send(address, request.as_bytes()).await
}

async fn response(mut stream: TcpStream) -> String {
    let mut text = String::new();
    tokio::time::timeout(DEADLINE, stream.read_to_string(&mut text))
        .await
        .unwrap()
        .unwrap();
    text
}

async fn accept(
    listener: &LoopbackListener,
) -> (CallbackConn, Result<CallbackRequest, RequestError>) {
    listener
        .accept_once(&SystemClock, DEADLINE, CancellationToken::new())
        .await
        .unwrap()
}

/// Drive `accept_once` while `client` runs; fails if a callback surfaces early.
async fn while_accepting<T>(listener: &LoopbackListener, client: impl Future<Output = T>) -> T {
    tokio::select! {
        biased;
        value = client => value,
        (_, request) = accept(listener) => panic!("unexpected callback: {request:?}"),
    }
}

async fn expect_callback(listener: &LoopbackListener, target: &str) -> CallbackConn {
    let (conn, request) = accept(listener).await;
    assert_eq!(request.unwrap().target, target);
    conn
}

#[tokio::test]
async fn idle_preconnect_does_not_block_a_later_callback() {
    let (listener, address) = bind(None, 1024).await;
    let idle = TcpStream::connect(address).await.unwrap();
    let partial = send(address, b"GET /callb").await;
    let client = get(address, CALLBACK).await;
    let conn = expect_callback(&listener, CALLBACK).await;
    conn.respond(200, "text/plain", "ok").await.unwrap();
    assert!(response(client).await.starts_with("HTTP/1.1 200"));
    drop((idle, partial));
}

#[tokio::test]
async fn non_callback_paths_get_404_until_the_callback_arrives() {
    let (listener, address) = bind(Some("/callback"), 1024).await;
    while_accepting(&listener, async {
        for target in [
            "/favicon.ico",
            "/",
            "/other?state=s&code=c",
            "/callback/extra?code=c",
        ] {
            let text = response(get(address, target).await).await;
            assert!(text.starts_with("HTTP/1.1 404"), "{target}: {text}");
        }
    })
    .await;
    let _client = get(address, CALLBACK).await;
    expect_callback(&listener, CALLBACK).await;
}

#[tokio::test]
async fn default_listener_skips_favicon_and_queryless_requests() {
    let (listener, address) = bind(None, 1024).await;
    while_accepting(&listener, async {
        for target in ["/favicon.ico", "/favicon.ico?v=2", "/", "/robots.txt"] {
            let text = response(get(address, target).await).await;
            assert!(text.starts_with("HTTP/1.1 404"), "{target}: {text}");
        }
    })
    .await;
    let _client = get(address, CALLBACK).await;
    expect_callback(&listener, CALLBACK).await;
}

#[tokio::test]
async fn broken_and_garbage_connections_do_not_abort_the_flow() {
    let (listener, address) = bind(Some("/callback"), 1024).await;
    while_accepting(&listener, async {
        // Closed without sending anything.
        drop(TcpStream::connect(address).await.unwrap());
        // Half-closed in the middle of the head.
        let mut half = send(address, b"GET /callback?code=c HTTP/1.1\r\n").await;
        half.shutdown().await.unwrap();
        assert_eq!(response(half).await, "");
        // Reset.
        let reset = send(address, b"GET /call").await;
        reset.set_zero_linger().unwrap();
        drop(reset);
        // Not HTTP at all, including a TLS-like preamble and non-UTF-8 bytes.
        for garbage in [
            b"\x16\x03\x01\x02\x00\x01\r\n\r\n".as_slice(),
            b"nonsense\r\n\r\n",
            b"\xff\xfe /callback\r\n\r\n",
            b"GET /callback\r\n\r\n",
            b"\r\n\r\n",
        ] {
            let text = response(send(address, garbage).await).await;
            assert!(text.starts_with("HTTP/1.1 404"), "{garbage:?}: {text}");
        }
    })
    .await;
    let _client = get(address, CALLBACK).await;
    expect_callback(&listener, CALLBACK).await;
}

#[tokio::test]
async fn oversized_heads_are_bounded() {
    let (listener, address) = bind(Some("/callback"), 64).await;
    while_accepting(&listener, async {
        for request in ["x".repeat(64), format!("GET /{}", "a".repeat(59))] {
            let text = response(send(address, request.as_bytes()).await).await;
            assert!(text.starts_with("HTTP/1.1 431"), "{text}");
        }
    })
    .await;
    // Over the limit on the callback path: still reported to the caller.
    for request in [
        format!("GET /callback?code={}", "c".repeat(45)),
        format!("GET /callback HTTP/1.1\r\nX: {}", "y".repeat(37)),
    ] {
        assert_eq!(request.len(), 64);
        let _client = send(address, request.as_bytes()).await;
        let (_, result) = accept(&listener).await;
        assert!(matches!(result, Err(RequestError::HeadTooLarge)));
    }
    // Exactly at the limit is accepted.
    let request = format!("GET /callback HTTP/1.1\r\nX: {}\r\n\r\n", "y".repeat(33));
    assert_eq!(request.len(), 64);
    let _client = send(address, request.as_bytes()).await;
    expect_callback(&listener, "/callback").await;
}

#[tokio::test]
async fn invalid_requests_on_the_callback_path_are_returned() {
    let (listener, address) = bind(Some("/callback"), 1024).await;
    for (request, expected) in [
        (
            "GET /callback?code=%ZZ HTTP/1.1\r\n\r\n",
            RequestError::MalformedPercentEncoding,
        ),
        (
            "POST /callback?code=c HTTP/1.1\r\n\r\n",
            RequestError::UnsupportedMethod,
        ),
        (
            "GET /callback?code=c HTTP/2\r\n\r\n",
            RequestError::UnsupportedVersion,
        ),
    ] {
        let _client = send(address, request.as_bytes()).await;
        let (_, result) = accept(&listener).await;
        assert_eq!(result.unwrap_err(), expected);
    }
}

#[tokio::test]
async fn connection_still_being_read_survives_between_calls() {
    let (listener, address) = bind(Some("/callback"), 1024).await;
    let mut slow = send(address, b"GET /callback?code=slow").await;
    let _probe = get(address, "/callback?code=probe").await;
    expect_callback(&listener, "/callback?code=probe").await;
    slow.write_all(b" HTTP/1.1\r\n\r\n").await.unwrap();
    expect_callback(&listener, "/callback?code=slow").await;
}

#[tokio::test]
async fn idle_connections_beyond_the_cap_evict_the_oldest() {
    let (listener, address) = bind(None, 1024).await;
    let mut idle = Vec::new();
    for _ in 0..40 {
        idle.push(TcpStream::connect(address).await.unwrap());
    }
    let mut oldest = idle.remove(0);
    while_accepting(&listener, async {
        let mut byte = [0];
        let read = tokio::time::timeout(DEADLINE, oldest.read(&mut byte))
            .await
            .expect("oldest idle connection was not evicted");
        assert!(matches!(read, Ok(0) | Err(_)));
    })
    .await;
    let _client = get(address, CALLBACK).await;
    expect_callback(&listener, CALLBACK).await;
}

#[test]
fn plus_is_a_space_and_encoded_plus_is_literal() {
    let items = parse_query("/cb+x?a+b=c+d&e=%2B&f=1%2B+2&%2B=+").unwrap();
    let pairs: Vec<_> = items
        .iter()
        .map(|item| (item.key.as_str(), item.value.as_deref()))
        .collect();
    assert_eq!(
        pairs,
        [
            ("a b", Some("c d")),
            ("e", Some("+")),
            ("f", Some("1+ 2")),
            ("+", Some(" ")),
        ]
    );
}
