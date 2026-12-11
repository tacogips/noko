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

#[tokio::test]
async fn wildcard_conditional_put_preserves_existing_and_rejects_second_create() {
    use noko_plugin_s3_core::EntityTag;
    let (_dir, backend, bucket) = setup();
    put(&backend, &bucket, "existing", b"original")
        .await
        .unwrap();
    let request = |key: &str, body: &[u8]| PutObjectRequest {
        bucket: bucket.clone(),
        key: ObjectKey::parse(key).unwrap(),
        body: body.to_vec(),
        conditions: WriteConditions {
            if_match: None,
            if_none_match: Some(EntityTag::parse("*").unwrap()),
        },
    };
    assert_eq!(
        backend
            .put_object(request("existing", b"replacement"))
            .await
            .unwrap_err(),
        BackendError::PreconditionFailed
    );
    assert_eq!(
        backend
            .get_object(
                &bucket,
                &ObjectKey::parse("existing").unwrap(),
                None,
                &ReadConditions::default()
            )
            .await
            .unwrap()
            .body,
        b"original"
    );
    let (first, second) = tokio::join!(
        backend.put_object(request("new", b"first")),
        backend.put_object(request("new", b"second"))
    );
    assert_eq!(usize::from(first.is_ok()) + usize::from(second.is_ok()), 1);
    assert!(
        matches!(first, Err(BackendError::PreconditionFailed))
            || matches!(second, Err(BackendError::PreconditionFailed))
    );
}

#[test]
fn recovery_rejects_deep_directory_tree_without_recursing() {
    let dir = tempfile::tempdir().unwrap();
    use rustix::fs::{self, Mode, OFlags};
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC;
    let mut fd = fs::open(dir.path(), flags, Mode::empty()).unwrap();
    for _ in 0..521 {
        fs::mkdirat(&fd, "d", Mode::from_raw_mode(0o700)).unwrap();
        fd = fs::openat(&fd, "d", flags, Mode::empty()).unwrap();
    }
    drop(fd);
    assert!(matches!(
        PosixBackend::open(
            &dir.path().canonicalize().unwrap(),
            LayoutPolicy::SharedLocalDirectory,
            DurabilityMode::Relaxed
        ),
        Err(BackendError::RecoveryLimitExceeded)
    ));
    // Lift each child to the root before removing its now-empty parent.
    // This avoids both PATH_MAX and repeatedly reopening the whole chain.
    let root = fs::open(dir.path(), flags, Mode::empty()).unwrap();
    for _ in 1..521 {
        let child = fs::openat(&root, "d", flags, Mode::empty()).unwrap();
        fs::renameat(&child, "d", &root, "next").unwrap();
        fs::unlinkat(&root, "d", fs::AtFlags::REMOVEDIR).unwrap();
        fs::renameat(&root, "next", &root, "d").unwrap();
    }
    fs::unlinkat(&root, "d", fs::AtFlags::REMOVEDIR).unwrap();
}

#[tokio::test]
async fn recovery_reopens_deepest_valid_shared_key() {
    let old_limit = rustix::process::getrlimit(rustix::process::Resource::Nofile);
    rustix::process::setrlimit(
        rustix::process::Resource::Nofile,
        rustix::process::Rlimit {
            current: Some(256),
            maximum: old_limit.maximum,
        },
    )
    .unwrap();
    let (dir, backend, bucket) = setup();
    let key = format!("{}x", "a/".repeat(511));
    put(&backend, &bucket, &key, b"value").await.unwrap();
    drop(backend);
    let reopened = PosixBackend::open(
        &dir.path().canonicalize().unwrap(),
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Relaxed,
    )
    .unwrap();
    assert_eq!(
        reopened
            .get_object(
                &bucket,
                &ObjectKey::parse(&key).unwrap(),
                None,
                &ReadConditions::default()
            )
            .await
            .unwrap()
            .body,
        b"value"
    );
    rustix::process::setrlimit(rustix::process::Resource::Nofile, old_limit).unwrap();
}

#[test]
fn recovery_opens_wide_store_over_old_directory_limit() {
    let dir = tempfile::tempdir().unwrap();
    for i in 0..10_001 {
        std::fs::create_dir(dir.path().join(format!("d{i}"))).unwrap();
    }
    assert!(
        PosixBackend::open(
            &dir.path().canonicalize().unwrap(),
            LayoutPolicy::SharedLocalDirectory,
            DurabilityMode::Relaxed
        )
        .is_ok()
    );
}

#[tokio::test]
async fn wildcard_read_conditions_follow_object_existence() {
    use noko_plugin_s3_core::EntityTag;
    let (_dir, backend, bucket) = setup();
    let key = ObjectKey::parse("object").unwrap();
    let wildcard = EntityTag::parse("*").unwrap();
    let matches = ReadConditions {
        if_match: Some(wildcard.clone()),
        if_none_match: None,
    };
    assert_eq!(
        backend
            .get_object(&bucket, &key, None, &matches)
            .await
            .unwrap_err(),
        BackendError::PreconditionFailed
    );
    put(&backend, &bucket, "object", b"value").await.unwrap();
    assert_eq!(
        backend
            .get_object(&bucket, &key, None, &matches)
            .await
            .unwrap()
            .body,
        b"value"
    );
    let none = ReadConditions {
        if_match: None,
        if_none_match: Some(wildcard),
    };
    assert_eq!(
        backend
            .get_object(&bucket, &key, None, &none)
            .await
            .unwrap_err(),
        BackendError::NotModified
    );
}

#[tokio::test]
async fn head_streams_large_objects_and_read_respects_limit() {
    let (dir, backend, bucket) = setup();
    let backend = backend.with_max_object_bytes(16);
    let body = vec![42u8; 150_000];
    std::fs::write(dir.path().join("bucket/large"), &body).unwrap();
    let key = ObjectKey::parse("large").unwrap();
    let metadata = backend.head_object(&bucket, &key).await.unwrap();
    let expected = ring::digest::digest(&ring::digest::SHA256, &body)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    assert_eq!(metadata.size, body.len() as u64);
    assert_eq!(metadata.etag.unwrap().as_str(), expected);
    assert_eq!(
        backend
            .get_object(&bucket, &key, None, &ReadConditions::default())
            .await
            .unwrap_err(),
        BackendError::EntityTooLarge
    );
}

#[tokio::test]
async fn listing_hashes_multiple_buffers_and_preserves_off_page_limit_errors() {
    let (dir, backend, bucket) = setup();
    let backend = backend.with_max_object_bytes(150_000);
    let body = vec![42; 140_000];
    std::fs::write(dir.path().join("bucket/a"), &body).unwrap();
    let request = ListRequest {
        bucket,
        prefix: String::new(),
        delimiter: None,
        continuation_token: None,
        max_keys: 1,
    };
    let page = backend.list_objects_v2(&request).await.unwrap();
    let expected = ring::digest::digest(&ring::digest::SHA256, &body)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    assert_eq!(page.objects[0].size, body.len() as u64);
    assert_eq!(page.objects[0].etag.as_ref().unwrap().as_str(), expected);
    std::fs::write(dir.path().join("bucket/z"), vec![0; 150_001]).unwrap();
    assert_eq!(
        backend.list_objects_v2(&request).await.unwrap_err(),
        BackendError::EntityTooLarge
    );
}
