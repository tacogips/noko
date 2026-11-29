use noko_plugin_s3_backend_posix::PosixBackend;
use noko_plugin_s3_core::{
    Backend, BackendError, BucketName, ByteRange, DurabilityMode, LayoutPolicy, ListRequest,
    ObjectKey, PutObjectRequest, ReadConditions, WriteConditions,
};
fn setup() -> (tempfile::TempDir, PosixBackend, BucketName) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("bucket")).unwrap();
    let backend = PosixBackend::open(
        &dir.path().canonicalize().unwrap(),
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Data,
    )
    .unwrap();
    (dir, backend, BucketName::parse("bucket").unwrap())
}
async fn put(
    backend: &PosixBackend,
    bucket: &BucketName,
    key: &str,
    body: &[u8],
) -> Result<noko_plugin_s3_core::ObjectMetadata, BackendError> {
    backend
        .put_object(PutObjectRequest {
            bucket: bucket.clone(),
            key: ObjectKey::parse(key).unwrap(),
            body: body.to_vec(),
            conditions: WriteConditions::default(),
        })
        .await
}
#[tokio::test]
async fn conditional_ranges_and_close() {
    let (_dir, backend, bucket) = setup();
    let key = ObjectKey::parse("a/b").unwrap();
    let metadata = put(&backend, &bucket, "a/b", b"abcdef").await.unwrap();
    let result = backend
        .get_object(
            &bucket,
            &key,
            Some(ByteRange {
                start: 1,
                end_inclusive: 3,
            }),
            &ReadConditions {
                if_match: metadata.etag.clone(),
                if_none_match: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(result.body, b"bcd");
    assert_eq!(
        backend
            .get_object(
                &bucket,
                &key,
                None,
                &ReadConditions {
                    if_match: None,
                    if_none_match: metadata.etag
                }
            )
            .await
            .unwrap_err(),
        BackendError::NotModified
    );
    backend.close().await.unwrap();
    assert_eq!(
        put(&backend, &bucket, "another", b"x").await.unwrap_err(),
        BackendError::Unavailable
    );
}
#[tokio::test]
async fn listing_prefix_delimiter_and_pagination() {
    let (_dir, backend, bucket) = setup();
    for key in ["folder/a", "folder/b", "folder/sub/c"] {
        put(&backend, &bucket, key, b"x").await.unwrap();
    }
    let mut request = ListRequest {
        bucket,
        prefix: "folder/".into(),
        delimiter: Some("/".into()),
        continuation_token: None,
        max_keys: 2,
    };
    let first = backend.list_objects_v2(&request).await.unwrap();
    assert_eq!(first.objects.len(), 2);
    assert!(first.next_token.is_some());
    request.continuation_token = first.next_token;
    let second = backend.list_objects_v2(&request).await.unwrap();
    assert_eq!(second.common_prefixes, vec!["folder/sub/"]);
    assert!(second.next_token.is_none());
}
#[cfg(unix)]
#[tokio::test]
async fn intermediate_symlink_is_rejected() {
    use std::os::unix::fs::symlink;
    let (dir, backend, bucket) = setup();
    let outside = tempfile::tempdir().unwrap();
    symlink(outside.path(), dir.path().join("bucket/link")).unwrap();
    assert_eq!(
        put(&backend, &bucket, "link/file", b"x").await.unwrap_err(),
        BackendError::AccessDenied
    );
    assert!(!outside.path().join("file").exists());
}

#[tokio::test]
async fn managed_keys_support_prefix_collisions_and_long_names() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    std::fs::create_dir(root.join(".s3-gateway-objects")).unwrap();
    std::fs::create_dir(root.join(".s3-gateway-objects/bucket")).unwrap();
    let backend = PosixBackend::open(
        &root,
        LayoutPolicy::ManagedPrivateLayout,
        DurabilityMode::Relaxed,
    )
    .unwrap();
    let bucket = BucketName::parse("bucket").unwrap();
    let long_key = "x".repeat(1024);
    for (key, body) in [
        ("a", b"one".as_slice()),
        ("a/b", b"two".as_slice()),
        (long_key.as_str(), b"long".as_slice()),
    ] {
        put(&backend, &bucket, key, body).await.unwrap();
        assert_eq!(
            backend
                .get_object(
                    &bucket,
                    &ObjectKey::parse(key).unwrap(),
                    None,
                    &ReadConditions::default()
                )
                .await
                .unwrap()
                .body,
            body
        );
    }
    let page = backend
        .list_objects_v2(&ListRequest {
            bucket,
            prefix: String::new(),
            delimiter: None,
            continuation_token: None,
            max_keys: 10,
        })
        .await
        .unwrap();
    assert_eq!(page.objects.len(), 3);
}
