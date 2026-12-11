#![forbid(unsafe_code)]
use http::{Request, StatusCode};
use noko_plugin_s3_app::{Application, TelemetrySink};
use noko_plugin_s3_config::S3Config;
use noko_plugin_s3_core::*;
use noko_plugin_s3_credfile::load_inbound_file;
use noko_plugin_s3_sigv4::{SigningRequest, sha256_hex, sign_upstream_request};
use std::{
    collections::BTreeMap,
    io::{self, Write},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use zeroize::Zeroizing;

#[derive(Default)]
struct Memory {
    data: Mutex<BTreeMap<String, Vec<u8>>>,
    probes: AtomicUsize,
}
fn meta(key: &ObjectKey, bytes: &[u8]) -> ObjectMetadata {
    ObjectMetadata {
        key: key.clone(),
        size: bytes.len() as u64,
        etag: None,
        version: None,
    }
}
impl Backend for Memory {
    fn kind(&self) -> BackendKind {
        BackendKind::Posix
    }
    fn capabilities(&self) -> Vec<Capability> {
        vec![]
    }
    fn probe_ready(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            self.probes.fetch_add(1, Ordering::SeqCst);
            tokio::time::sleep(Duration::from_millis(30)).await;
            Ok(())
        })
    }
    fn head_bucket<'a>(&'a self, _: &'a BucketName) -> BackendFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
    fn list_objects_v2<'a>(&'a self, _: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        Box::pin(async move {
            Ok(ListPage {
                objects: self
                    .data
                    .lock()
                    .unwrap()
                    .iter()
                    .map(|(k, v)| meta(&ObjectKey::parse(k).unwrap(), v))
                    .collect(),
                ..Default::default()
            })
        })
    }
    fn head_object<'a>(
        &'a self,
        _: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        Box::pin(async move {
            self.data
                .lock()
                .unwrap()
                .get(key.as_str())
                .map(|v| meta(key, v))
                .ok_or(BackendError::NoSuchKey)
        })
    }
    fn get_object<'a>(
        &'a self,
        _: &'a BucketName,
        key: &'a ObjectKey,
        _: Option<ByteRange>,
        _: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult> {
        Box::pin(async move {
            let body = self
                .data
                .lock()
                .unwrap()
                .get(key.as_str())
                .cloned()
                .ok_or(BackendError::NoSuchKey)?;
            Ok(GetObjectResult {
                metadata: meta(key, &body),
                body,
            })
        })
    }
    fn put_object(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        Box::pin(async move {
            let metadata = meta(&request.key, &request.body);
            let mut data = self.data.lock().unwrap();
            if request
                .conditions
                .if_none_match
                .as_ref()
                .is_some_and(|tag| tag.as_str() == "*")
                && data.contains_key(request.key.as_str())
            {
                return Err(BackendError::PreconditionFailed);
            }
            data.insert(request.key.to_string(), request.body);
            Ok(metadata)
        })
    }
    fn delete_object<'a>(&'a self, _: &'a BucketName, key: &'a ObjectKey) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            self.data.lock().unwrap().remove(key.as_str());
            Ok(())
        })
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}
#[derive(Clone, Default)]
struct Capture(Arc<Mutex<Vec<u8>>>);
impl Write for Capture {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(b);
        Ok(b.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
fn config() -> S3Config {
    serde_json::from_str(r#"{"listener":{"bindAddr":"127.0.0.1:0","developmentPlaintext":true},"limits":{"maxHeaderBytes":1024,"maxObjectBytes":1024,"maxChunkBytes":128,"maxInFlightBytes":2048,"maxConcurrentRequests":2,"maxXmlBytes":1024},"addressingStyles":["path"],"health":{"enabled":true},"authorization":{"grants":[{"principal":"sensitive-principal","operation":"putObject","bucket":"secret-bucket"},{"principal":"sensitive-principal","operation":"getObject","bucket":"secret-bucket"},{"principal":"sensitive-principal","operation":"headObject","bucket":"secret-bucket"},{"principal":"sensitive-principal","operation":"listObjectsV2","bucket":"secret-bucket"},{"principal":"sensitive-principal","operation":"deleteObject","bucket":"secret-bucket"}]},"backend":{"kind":"posix","rootDir":"/tmp/data","layoutPolicy":"managedPrivateLayout","durabilityMode":"strict"}}"#).unwrap()
}
#[cfg(unix)]
fn fixture() -> (Application, Arc<Memory>, Capture) {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("credentials.json");
    std::fs::write(&path, r#"{"version":1,"records":[{"accessKeyId":"example-access","secretAccessKey":"example-secret-key-123456","principalId":"sensitive-principal"}]}"#).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let credentials = load_inbound_file(&path).unwrap();
    let keys = PaginationKeyRing {
        active_key_id: "one".into(),
        keys: BTreeMap::from([("one".into(), Zeroizing::new([7; 32]))]),
    };
    let backend = Arc::new(Memory::default());
    let capture = Capture::default();
    let app = Application::from_config(
        config(),
        backend.clone(),
        credentials,
        keys,
        TelemetrySink::new(capture.clone()),
    )
    .unwrap();
    (app, backend, capture)
}
fn signed(method: &str, uri: &str, body: &[u8]) -> Request<Vec<u8>> {
    let timestamp = chrono::Utc::now().format("%Y%m%dT%H%M%SZ").to_string();
    let hash = sha256_hex(body);
    let (path, query) = uri.split_once('?').unwrap_or((uri, ""));
    let headers = vec![
        ("host".into(), "localhost".into()),
        ("x-amz-content-sha256".into(), hash.clone()),
        ("x-amz-date".into(), timestamp.clone()),
    ];
    let request = SigningRequest {
        method: method.into(),
        raw_path: path.into(),
        raw_query: query.into(),
        headers,
    };
    let credentials = UpstreamCredentials {
        access_key_id: "example-access".into(),
        secret_access_key: SecretBytes::new(b"example-secret-key-123456".to_vec()),
    };
    let authorization = sign_upstream_request(&request, &credentials, "us-east-1").unwrap();
    Request::builder()
        .method(method)
        .uri(uri)
        .header("host", "localhost")
        .header("x-amz-date", timestamp)
        .header("x-amz-content-sha256", hash)
        .header("authorization", authorization)
        .body(body.to_vec())
        .unwrap()
}
#[cfg(unix)]
#[tokio::test]
async fn authorized_pipeline_and_private_telemetry() {
    let (app, _, capture) = fixture();
    assert_eq!(
        app.handle(
            Request::builder()
                .uri("/secret-bucket/private-key")
                .body(vec![])
                .unwrap()
        )
        .await
        .status(),
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        app.handle(signed("GET", "/another-bucket/private-key", b""))
            .await
            .status(),
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        app.handle(signed("PUT", "/secret-bucket/private-key", b"contents"))
            .await
            .status(),
        StatusCode::OK
    );
    let got = app
        .handle(signed("GET", "/secret-bucket/private-key", b""))
        .await;
    assert_eq!(got.status(), StatusCode::OK);
    assert_eq!(got.body(), b"contents");
    assert_eq!(
        app.handle(signed("HEAD", "/secret-bucket/private-key", b""))
            .await
            .status(),
        StatusCode::OK
    );
    let list = app
        .handle(signed("GET", "/secret-bucket?list-type=2", b""))
        .await;
    assert_eq!(list.status(), StatusCode::OK);
    assert!(String::from_utf8_lossy(list.body()).contains("private-key"));
    assert_eq!(
        app.handle(signed("DELETE", "/secret-bucket/private-key", b""))
            .await
            .status(),
        StatusCode::NO_CONTENT
    );
    let mut forged = signed("PUT", "/secret-bucket/private-key", b"signed");
    *forged.body_mut() = b"different".to_vec();
    assert_eq!(app.handle(forged).await.status(), StatusCode::FORBIDDEN);
    let log = String::from_utf8(capture.0.lock().unwrap().clone()).unwrap();
    for sensitive in [
        "secret-bucket",
        "private-key",
        "sensitive-principal",
        "Authorization",
        "example-access",
    ] {
        assert!(!log.contains(sensitive), "telemetry exposed {sensitive}");
    }
    for line in log.lines() {
        let entry: serde_json::Value = serde_json::from_str(line).unwrap();
        let keys = entry.as_object().unwrap();
        assert_eq!(keys.len(), 5);
        for key in ["timestamp", "operation", "status", "duration_ms", "bytes"] {
            assert!(keys.contains_key(key));
        }
    }
}
#[cfg(unix)]
#[tokio::test]
async fn concurrent_readiness_probes_coalesce() {
    let (app, backend, _) = fixture();
    let app = Arc::new(app);
    let mut tasks = tokio::task::JoinSet::new();
    for _ in 0..16 {
        let app = app.clone();
        tasks.spawn(async move {
            app.handle(
                Request::builder()
                    .uri("/.well-known/s3-gateway/ready")
                    .body(vec![])
                    .unwrap(),
            )
            .await
            .status()
        });
    }
    while let Some(result) = tasks.join_next().await {
        assert_eq!(result.unwrap(), StatusCode::OK);
    }
    assert_eq!(backend.probes.load(Ordering::SeqCst), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn presigned_mixed_case_payload_hash_rejects_body_tampering() {
    use noko_plugin_s3_sigv4::{RawPath, RawQuery, sign_string, signing_key};
    let (app, _, _) = fixture();
    let time = chrono::Utc::now().format("%Y%m%dT%H%M%SZ").to_string();
    let day = &time[..8];
    let path = "/secret-bucket/private-key";
    let payload = sha256_hex(b"signed-body");
    let query = format!(
        "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=example-access%2F{day}%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date={time}&X-Amz-Expires=60&X-Amz-SignedHeaders=host&X-Amz-Content-Sha256={payload}"
    );
    let canonical = format!(
        "PUT\n{}\n{}\nhost:localhost\n\nhost\n{payload}",
        RawPath(path).canonicalize().unwrap(),
        RawQuery(&query).canonicalize().unwrap()
    );
    let signing = format!(
        "AWS4-HMAC-SHA256\n{time}\n{day}/us-east-1/s3/aws4_request\n{}",
        sha256_hex(canonical.as_bytes())
    );
    let signature = sign_string(
        &signing_key(b"example-secret-key-123456", day, "us-east-1", "s3"),
        &signing,
    );
    let uri = format!("{path}?{query}&X-Amz-Signature={signature}");
    let make = |body: &[u8]| {
        Request::builder()
            .method("PUT")
            .uri(&uri)
            .header("host", "localhost")
            .body(body.to_vec())
            .unwrap()
    };
    assert_eq!(
        app.handle(make(b"signed-body")).await.status(),
        StatusCode::OK
    );
    assert_eq!(
        app.handle(make(b"tampered-body")).await.status(),
        StatusCode::FORBIDDEN
    );
}

#[cfg(unix)]
#[tokio::test]
async fn pagination_token_is_bound_to_matching_grant_prefix() {
    use noko_plugin_s3_pagetoken::{PageTokenCodec, PageTokenScope};
    let (app, _, _) = fixture();
    let keys = PaginationKeyRing {
        active_key_id: "one".into(),
        keys: BTreeMap::from([("one".into(), Zeroizing::new([7; 32]))]),
    };
    let codec = PageTokenCodec::new(keys).unwrap();
    let mut scope = PageTokenScope {
        backend: "Posix".into(),
        principal: "sensitive-principal".into(),
        operation: "ListObjectsV2".into(),
        bucket: "secret-bucket".into(),
        grant_prefix: String::new(),
        requested_prefix: "abc".into(),
        delimiter: String::new(),
    };
    let now = chrono::Utc::now().timestamp() as u64;
    let token = codec.encode(&scope, "cursor", now).unwrap();
    let uri = format!("/secret-bucket?list-type=2&prefix=abc&continuation-token={token}");
    assert_eq!(
        app.handle(signed("GET", &uri, b"")).await.status(),
        StatusCode::OK
    );
    scope.grant_prefix = "a".into();
    let stale = codec.encode(&scope, "cursor", now).unwrap();
    let uri = format!("/secret-bucket?list-type=2&prefix=abc&continuation-token={stale}");
    assert_eq!(
        app.handle(signed("GET", &uri, b"")).await.status(),
        StatusCode::BAD_REQUEST
    );
}

#[cfg(unix)]
#[tokio::test]
async fn wildcard_conditional_put_returns_http_412() {
    let (app, _, _) = fixture();
    let uri = "/secret-bucket/private-key";
    assert_eq!(
        app.handle(signed("PUT", uri, b"original")).await.status(),
        StatusCode::OK
    );
    let mut conditional = signed("PUT", uri, b"replacement");
    conditional
        .headers_mut()
        .insert(http::header::IF_NONE_MATCH, "*".parse().unwrap());
    assert_eq!(
        app.handle(conditional).await.status(),
        StatusCode::PRECONDITION_FAILED
    );
    assert_eq!(
        app.handle(signed("GET", uri, b"")).await.body(),
        b"original"
    );
}
