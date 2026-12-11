#![forbid(unsafe_code)]
use noko_plugin_s3_app::{Application, InboundCredentialStore, PaginationKeyRing, TelemetrySink};
use noko_plugin_s3_config::S3Config;
use noko_plugin_s3_core::*;
use noko_plugin_s3_server::{ConnectionLimits, S3Server};
use std::{
    collections::BTreeMap,
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    sync::Semaphore,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;
struct BackendStub {
    started: Semaphore,
    proceed: Semaphore,
    finished: AtomicBool,
    closed_after: AtomicBool,
}
impl BackendStub {
    fn new() -> Self {
        Self {
            started: Semaphore::new(0),
            proceed: Semaphore::new(0),
            finished: AtomicBool::new(false),
            closed_after: AtomicBool::new(false),
        }
    }
}
impl Backend for BackendStub {
    fn kind(&self) -> BackendKind {
        BackendKind::Posix
    }
    fn capabilities(&self) -> Vec<Capability> {
        vec![]
    }
    fn probe_ready(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            self.started.add_permits(1);
            self.proceed.acquire().await.unwrap().forget();
            self.finished.store(true, Ordering::SeqCst);
            Ok(())
        })
    }
    fn head_bucket<'a>(&'a self, _: &'a BucketName) -> BackendFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
    fn list_objects_v2<'a>(&'a self, _: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        Box::pin(async { Err(BackendError::Unavailable) })
    }
    fn head_object<'a>(
        &'a self,
        _: &'a BucketName,
        _: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        Box::pin(async { Err(BackendError::Unavailable) })
    }
    fn get_object<'a>(
        &'a self,
        _: &'a BucketName,
        _: &'a ObjectKey,
        _: Option<ByteRange>,
        _: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult> {
        Box::pin(async { Err(BackendError::Unavailable) })
    }
    fn put_object(&self, _: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        Box::pin(async { Err(BackendError::Unavailable) })
    }
    fn delete_object<'a>(&'a self, _: &'a BucketName, _: &'a ObjectKey) -> BackendFuture<'a, ()> {
        Box::pin(async { Err(BackendError::Unavailable) })
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            self.closed_after
                .store(self.finished.load(Ordering::SeqCst), Ordering::SeqCst);
            Ok(())
        })
    }
}
fn app(backend: Arc<BackendStub>) -> Arc<Application> {
    app_with_header_limit(backend, 1024)
}
fn tls_app(
    backend: Arc<BackendStub>,
    cert: &std::path::Path,
    key: &std::path::Path,
) -> Arc<Application> {
    configured_app(backend, 1024, |config| {
        config.listener.development_plaintext = false;
        config.listener.tls_cert_path = Some(cert.into());
        config.listener.tls_key_path = Some(key.into());
    })
}
fn app_with_header_limit(backend: Arc<BackendStub>, max_header_bytes: usize) -> Arc<Application> {
    configured_app(backend, max_header_bytes, |_| {})
}
fn configured_app(
    backend: Arc<BackendStub>,
    max_header_bytes: usize,
    adjust: impl FnOnce(&mut S3Config),
) -> Arc<Application> {
    let mut config: S3Config = serde_json::from_str(r#"{"listener":{"bindAddr":"127.0.0.1:0","developmentPlaintext":true},"limits":{"maxHeaderBytes":1024,"maxObjectBytes":16,"maxChunkBytes":8,"maxInFlightBytes":32,"maxConcurrentRequests":1,"maxXmlBytes":1024},"addressingStyles":["path"],"health":{"enabled":true},"backend":{"kind":"posix","rootDir":"/tmp/data","layoutPolicy":"managedPrivateLayout","durabilityMode":"strict"}}"#).unwrap();
    config.limits.max_header_bytes = max_header_bytes;
    adjust(&mut config);
    let keys = PaginationKeyRing {
        active_key_id: "one".into(),
        keys: BTreeMap::from([("one".into(), Zeroizing::new([7; 32]))]),
    };
    Arc::new(
        Application::from_config(
            config,
            backend,
            InboundCredentialStore::default(),
            keys,
            TelemetrySink::default(),
        )
        .unwrap(),
    )
}
async fn request(addr: SocketAddr, raw: &str) -> String {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(raw.as_bytes()).await.unwrap();
    let mut bytes = Vec::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(3),
        stream.read_to_end(&mut bytes),
    )
    .await
    .unwrap()
    .unwrap();
    String::from_utf8_lossy(&bytes).into_owned()
}
#[tokio::test]
async fn limits_and_drain_before_close() {
    let backend = Arc::new(BackendStub::new());
    let server = S3Server::bind(app(backend.clone())).await.unwrap();
    let addr = server.local_addr().unwrap();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(server.serve(cancel.clone()));
    let response = request(addr,"PUT /bucket/key HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\nConnection: close\r\n\r\n").await;
    assert!(response.starts_with("HTTP/1.1 413"), "{response}");
    let response = request(addr,"PUT /bucket/key HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n9\r\n123456789\r\n0\r\n\r\n").await;
    assert!(response.starts_with("HTTP/1.1 413"), "{response}");
    let response = request(addr,"PUT /bucket/key HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n8\r\n12345678\r\n8\r\n12345678\r\n1\r\nx\r\n0\r\n\r\n").await;
    assert!(response.starts_with("HTTP/1.1 413"), "{response}");
    let headers = format!(
        "GET / HTTP/1.1\r\nHost: localhost\r\nX-Large: {}\r\nConnection: close\r\n\r\n",
        "a".repeat(1100)
    );
    let response = request(addr, &headers).await;
    assert!(response.starts_with("HTTP/1.1 431"), "{response}");
    let slow = tokio::spawn(request(
        addr,
        "GET /.well-known/s3-gateway/ready HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    ));
    tokio::time::timeout(std::time::Duration::from_secs(3), backend.started.acquire())
        .await
        .unwrap()
        .unwrap()
        .forget();
    let response = request(
        addr,
        "GET /.well-known/s3-gateway/live HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    .await;
    assert!(response.starts_with("HTTP/1.1 503"), "{response}");
    cancel.cancel();
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(TcpStream::connect(addr).await.is_err());
    assert!(!backend.closed_after.load(Ordering::SeqCst));
    backend.proceed.add_permits(1);
    let response = slow.await.unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    task.await.unwrap().unwrap();
    assert!(backend.closed_after.load(Ordering::SeqCst));
}

#[tokio::test]
async fn excessive_header_count_is_rejected_below_byte_limit() {
    let backend = Arc::new(BackendStub::new());
    let server = S3Server::bind(app_with_header_limit(backend, 65_536))
        .await
        .unwrap();
    let addr = server.local_addr().unwrap();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(server.serve(cancel.clone()));
    let mut raw = String::from("GET / HTTP/1.1\r\nHost: localhost\r\n");
    for _ in 0..1025 {
        raw.push_str("x: a\r\n");
    }
    raw.push_str("Connection: close\r\n\r\n");
    assert!(raw.len() < 65_536);
    let response = request(addr, &raw).await;
    assert!(response.starts_with("HTTP/1.1 431"), "{response}");
    cancel.cancel();
    task.await.unwrap().unwrap();
}

fn limits(max_connections: usize) -> ConnectionLimits {
    ConnectionLimits {
        max_connections,
        handshake_timeout: std::time::Duration::from_millis(200),
        header_read_timeout: std::time::Duration::from_millis(200),
    }
}

/// Read until the server closes the connection.
async fn closed_by_server(stream: &mut TcpStream) -> Vec<u8> {
    let mut bytes = Vec::new();
    // A reset also counts as closed.
    let _ = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        stream.read_to_end(&mut bytes),
    )
    .await
    .expect("server must close a stalled connection");
    bytes
}

#[tokio::test]
async fn stalled_header_releases_the_only_connection_slot() {
    let backend = Arc::new(BackendStub::new());
    let server = S3Server::bind(app(backend))
        .await
        .unwrap()
        .with_connection_limits(limits(1));
    let addr = server.local_addr().unwrap();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(server.serve(cancel.clone()));
    let mut stalled = TcpStream::connect(addr).await.unwrap();
    stalled.write_all(b"GET / HTTP/1.1\r\n").await.unwrap();
    let waiting = tokio::spawn(request(
        addr,
        "GET /.well-known/s3-gateway/live HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    ));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(!waiting.is_finished(), "second peer must wait for a slot");
    closed_by_server(&mut stalled).await;
    let response = waiting.await.unwrap();
    assert!(response.starts_with("HTTP/1.1 200"), "{response}");
    cancel.cancel();
    task.await.unwrap().unwrap();
}

fn pem(label: &str, der: &[u8]) -> String {
    use base64::Engine as _;
    let body = base64::engine::general_purpose::STANDARD.encode(der);
    format!("-----BEGIN {label}-----\n{body}\n-----END {label}-----\n")
}

#[tokio::test]
async fn silent_tls_peer_is_disconnected() {
    let dir = tempfile::tempdir().unwrap();
    let issued = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let cert = dir.path().join("cert.pem");
    let key = dir.path().join("key.pem");
    std::fs::write(&cert, pem("CERTIFICATE", issued.cert.der())).unwrap();
    std::fs::write(&key, pem("PRIVATE KEY", &issued.key_pair.serialize_der())).unwrap();
    let backend = Arc::new(BackendStub::new());
    let server = S3Server::bind(tls_app(backend, &cert, &key))
        .await
        .unwrap()
        .with_connection_limits(limits(4));
    let addr = server.local_addr().unwrap();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(server.serve(cancel.clone()));
    let mut silent = TcpStream::connect(addr).await.unwrap();
    assert!(closed_by_server(&mut silent).await.is_empty());
    cancel.cancel();
    task.await.unwrap().unwrap();
}

#[test]
fn default_connection_limits_scale_with_request_concurrency() {
    for (requests, connections) in [(1, 64), (100, 400), (2_000, 4096), (10_000, 10_000)] {
        assert_eq!(
            ConnectionLimits::for_concurrency(requests).max_connections,
            connections
        );
    }
}
