#![forbid(unsafe_code)]
use noko_plugin_s3_backend_upstream::UpstreamBackend;
use noko_plugin_s3_config::UpstreamBackendConfig;
use noko_plugin_s3_core::{
    Backend, BackendError, BucketName, ListRequest, ObjectKey, PutObjectRequest, SecretBytes,
    UpstreamCredentials, WriteConditions,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header_exists, method, path},
};

fn backend(server: &MockServer, dir: &std::path::Path, limit: usize) -> UpstreamBackend {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    noko_fsafe::ensure_private_dir(dir, &noko_fsafe::PrivateDirOptions::default()).unwrap();
    UpstreamBackend::new(
        UpstreamBackendConfig {
            endpoint: server.uri(),
            region: "us-east-1".into(),
            ca_cert_path: None,
            staging_dir: dir.to_path_buf(),
        },
        UpstreamCredentials {
            access_key_id: "test-key".into(),
            secret_access_key: SecretBytes::new(b"test-secret".to_vec()),
        },
        limit,
        1024,
    )
    .unwrap()
}
fn put() -> PutObjectRequest {
    PutObjectRequest {
        bucket: BucketName::parse("bucket").unwrap(),
        key: ObjectKey::parse("object").unwrap(),
        body: b"data".to_vec(),
        conditions: WriteConditions::default(),
    }
}
fn list() -> ListRequest {
    ListRequest {
        bucket: BucketName::parse("bucket").unwrap(),
        prefix: String::new(),
        delimiter: None,
        continuation_token: None,
        max_keys: 100,
    }
}

#[tokio::test]
async fn signed_put_cleans_staging_on_success_and_error() {
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 1024);
    Mock::given(method("PUT"))
        .and(path("/bucket/object"))
        .and(header_exists("authorization"))
        .respond_with(ResponseTemplate::new(200).insert_header("etag", "\"abc\""))
        .expect(1)
        .mount(&server)
        .await;
    assert!(client.put_object(put()).await.is_ok());
    assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
    server.reset().await;
    Mock::given(method("PUT"))
        .and(header_exists("authorization"))
        .respond_with(ResponseTemplate::new(503))
        .expect(1)
        .mount(&server)
        .await;
    assert!(client.put_object(put()).await.is_err());
    assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
}
#[tokio::test]
async fn redirects_and_unsafe_or_oversized_xml_are_rejected() {
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 128);
    for status in [302, 307] {
        server.reset().await;
        Mock::given(method("GET"))
            .respond_with(
                ResponseTemplate::new(status).insert_header("location", "http://127.0.0.1:1/"),
            )
            .expect(1)
            .mount(&server)
            .await;
        assert!(client.list_objects_v2(&list()).await.is_err());
    }
    for xml in [
        "<!DOCTYPE x><ListBucketResult/>",
        "<!ENTITY x 'y'><ListBucketResult/>",
        &"x".repeat(129),
    ] {
        server.reset().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_string(xml))
            .expect(1)
            .mount(&server)
            .await;
        assert!(client.list_objects_v2(&list()).await.is_err());
    }
}

#[tokio::test]
async fn staged_file_is_private_during_upload() {
    use std::os::unix::fs::PermissionsExt;
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 1024);
    let observed = Arc::new(AtomicBool::new(false));
    let flag = observed.clone();
    let staged = root.clone();
    Mock::given(method("PUT"))
        .respond_with(move |_: &wiremock::Request| {
            let files: Vec<_> = std::fs::read_dir(&staged).unwrap().collect();
            let mode = files
                .first()
                .unwrap()
                .as_ref()
                .unwrap()
                .metadata()
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            flag.store(files.len() == 1 && mode == 0o600, Ordering::SeqCst);
            ResponseTemplate::new(200)
        })
        .expect(1)
        .mount(&server)
        .await;
    client.put_object(put()).await.unwrap();
    assert!(observed.load(Ordering::SeqCst));
    assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
}

#[tokio::test]
async fn ranged_get_preserves_total_size() {
    use noko_plugin_s3_core::{ByteRange, ReadConditions};
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 1024);
    Mock::given(method("GET"))
        .respond_with(
            ResponseTemplate::new(206)
                .insert_header("content-range", "bytes 1-2/4")
                .set_body_string("at"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let object = client
        .get_object(
            &BucketName::parse("bucket").unwrap(),
            &ObjectKey::parse("object").unwrap(),
            Some(ByteRange {
                start: 1,
                end_inclusive: 2,
            }),
            &ReadConditions::default(),
        )
        .await
        .unwrap();
    assert_eq!(object.metadata.size, 4);
    assert_eq!(object.body, b"at");
}

#[tokio::test]
async fn signed_head_checks_metadata_and_fails_once_per_request() {
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 1024);
    let bucket = BucketName::parse("fixture-bucket").unwrap();
    let key = ObjectKey::parse("fixture/head-marker.txt").unwrap();

    let success = ResponseTemplate::new(200)
        .insert_header("etag", "\"fixture-etag\"")
        .set_body_bytes(b"synthetic head fixture");
    let denied = ResponseTemplate::new(403);
    let redirect = ResponseTemplate::new(307)
        .insert_header("location", format!("{}/unexpected-follow", server.uri()));
    for (response, expected_error) in [
        (success, None),
        (denied, Some(BackendError::AccessDenied)),
        (redirect, Some(BackendError::Unavailable)),
    ] {
        server.reset().await;
        Mock::given(method("HEAD"))
            .and(path("/fixture-bucket/fixture/head-marker.txt"))
            .and(header_exists("authorization"))
            .and(header_exists("x-amz-date"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;

        let result = client.head_object(&bucket, &key).await;
        if let Some(error) = expected_error {
            assert_eq!(result.unwrap_err(), error);
        } else {
            let metadata = result.expect("read fixture metadata");
            assert_eq!(metadata.key, key);
            assert_eq!(metadata.size, 22);
            assert_eq!(metadata.etag.unwrap().as_str(), "\"fixture-etag\"");
        }
        let requests = server.received_requests().await.expect("request log");
        let [request] = requests.as_slice() else {
            panic!("expected exactly one HEAD request");
        };
        let auth = request.headers["authorization"].to_str().unwrap();
        assert!(auth.starts_with("AWS4-HMAC-SHA256 Credential=test-key/"));
        assert!(auth.contains("/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="));
        assert!(!auth.contains("test-secret"));
        assert!(request.body.is_empty());
        assert!(request.url.query().is_none());
    }
}

#[tokio::test]
async fn signed_read_write_operations_exchange_synthetic_fixtures() {
    use noko_plugin_s3_core::{ByteRange, EntityTag, ReadConditions};
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let client = backend(&server, &root, 4096);
    let bucket = BucketName::parse("fixture-bucket").unwrap();
    let key = ObjectKey::parse("folder/item.txt").unwrap();

    Mock::given(method("HEAD"))
        .and(path("/fixture-bucket"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    client.head_bucket(&bucket).await.unwrap();
    Mock::given(method("GET")).and(path("/fixture-bucket"))
        .respond_with(ResponseTemplate::new(200).set_body_string(
            "<ListBucketResult><Contents><Key>folder/item.txt</Key></Contents><CommonPrefixes><Prefix>folder/sub/</Prefix></CommonPrefixes><NextContinuationToken>next-token</NextContinuationToken></ListBucketResult>",
        )).expect(1).mount(&server).await;
    Mock::given(method("HEAD"))
        .and(path("/fixture-bucket/folder/item.txt"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_string("data")
                .insert_header("etag", "\"fixture\""),
        )
        .expect(1)
        .mount(&server)
        .await;
    let page = client
        .list_objects_v2(&ListRequest {
            bucket: bucket.clone(),
            prefix: "folder/".into(),
            delimiter: Some("/".into()),
            continuation_token: Some("page +/=".into()),
            max_keys: 7,
        })
        .await
        .unwrap();
    assert_eq!(page.objects.len(), 1);
    assert_eq!(page.objects[0].key, key);
    assert_eq!(page.objects[0].size, 4);
    assert_eq!(
        page.objects[0].etag.as_ref().unwrap().as_str(),
        "\"fixture\""
    );
    assert_eq!(page.common_prefixes, ["folder/sub/"]);
    assert_eq!(page.next_token.as_deref(), Some("next-token"));
    Mock::given(method("GET"))
        .and(path("/fixture-bucket/folder/item.txt"))
        .respond_with(
            ResponseTemplate::new(206)
                .insert_header("content-range", "bytes 1-2/4")
                .insert_header("etag", "\"fixture\"")
                .set_body_string("at"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let object = client
        .get_object(
            &bucket,
            &key,
            Some(ByteRange {
                start: 1,
                end_inclusive: 2,
            }),
            &ReadConditions {
                if_match: Some(EntityTag::parse("\"fixture\"").unwrap()),
                if_none_match: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(object.body, b"at");
    assert_eq!(object.metadata.size, 4);
    assert_eq!(object.metadata.etag.unwrap().as_str(), "\"fixture\"");
    Mock::given(method("PUT"))
        .and(path("/fixture-bucket/folder/item.txt"))
        .respond_with(ResponseTemplate::new(200).insert_header("etag", "\"written\""))
        .expect(1)
        .mount(&server)
        .await;
    let written = client
        .put_object(PutObjectRequest {
            bucket: bucket.clone(),
            key: key.clone(),
            body: b"data".to_vec(),
            conditions: WriteConditions {
                if_match: None,
                if_none_match: Some(EntityTag::parse("\"old\"").unwrap()),
            },
        })
        .await
        .unwrap();
    assert_eq!(written.size, 4);
    assert_eq!(written.etag.unwrap().as_str(), "\"written\"");
    Mock::given(method("DELETE"))
        .and(path("/fixture-bucket/folder/item.txt"))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(&server)
        .await;
    client.delete_object(&bucket, &key).await.unwrap();

    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 6);
    for request in &requests {
        let auth = request.headers["authorization"].to_str().unwrap();
        assert!(auth.starts_with("AWS4-HMAC-SHA256 Credential=test-key/"));
        assert!(auth.contains("/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="));
        assert!(!auth.contains("test-secret"));
        assert!(request.headers.contains_key("x-amz-date"));
        assert!(request.headers.contains_key("x-amz-content-sha256"));
    }
    let query: std::collections::HashMap<_, _> =
        requests[1].url.query_pairs().into_owned().collect();
    assert_eq!(query.len(), 5);
    assert_eq!(query["list-type"], "2");
    assert_eq!(query["prefix"], "folder/");
    assert_eq!(query["delimiter"], "/");
    assert_eq!(query["continuation-token"], "page +/=");
    assert_eq!(query["max-keys"], "7");
    assert_eq!(requests[3].headers["range"], "bytes=1-2");
    assert_eq!(requests[3].headers["if-match"], "\"fixture\"");
    assert_eq!(requests[4].headers["if-none-match"], "\"old\"");
    assert_eq!(requests[4].body, b"data");
    for index in [0, 1, 2, 3, 5] {
        assert!(requests[index].body.is_empty());
    }
    for index in [0, 2, 3, 4, 5] {
        assert!(requests[index].url.query().is_none());
    }
}

#[test]
fn upstream_endpoint_rejects_unsafe_origins_before_filesystem_access() {
    for endpoint in [
        "http://localhost:9000",
        "http://storage.example.test",
        "https://@storage.example.test",
        "https://user@storage.example.test",
        "https://storage.example.test?token=x",
        "https://storage.example.test#fragment",
    ] {
        let config = UpstreamBackendConfig {
            endpoint: endpoint.into(),
            region: "us-east-1".into(),
            ca_cert_path: None,
            staging_dir: "unused".into(),
        };
        let credentials = UpstreamCredentials {
            access_key_id: "test-key".into(),
            secret_access_key: SecretBytes::new(b"test-secret".to_vec()),
        };
        assert!(
            matches!(
                UpstreamBackend::new(config, credentials, 1024, 1024),
                Err(BackendError::InvalidArgument)
            ),
            "{endpoint}"
        );
    }
}
