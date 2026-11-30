//! Explicitly enabled HEAD for a synthetic object in a dedicated AWS S3 test bucket.

use std::{os::unix::fs::PermissionsExt, time::Duration};

use noko_plugin_s3_backend_upstream::UpstreamBackend;
use noko_plugin_s3_config::UpstreamBackendConfig;
use noko_plugin_s3_core::{
    Backend, BackendError, BucketName, ObjectKey, SecretBytes, UpstreamCredentials,
};

const FIXTURE_KEY: &str = "noko-fixtures/head-readiness.txt";

fn commercial_region(region: &str) -> bool {
    let mut chunks = region.split('-');
    matches!(
        (chunks.next(), chunks.next(), chunks.next(), chunks.next()),
        (Some(country), Some(area), Some(number), None)
            if country.len() == 2
                && country != "cn"
                && country.bytes().all(|byte| byte.is_ascii_lowercase())
                && !area.is_empty()
                && area.bytes().all(|byte| byte.is_ascii_lowercase())
                && !number.is_empty()
                && number.bytes().all(|byte| byte.is_ascii_digit())
    )
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_S3=1, a dedicated AWS key and a preseeded synthetic object"]
async fn live_s3_head_object_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_S3").as_deref() == Ok("1"),
        "live S3 test requires NOKO_TEST_LIVE_S3=1"
    );
    let access_key_id = std::env::var("NOKO_TEST_S3_ACCESS_KEY_ID")
        .unwrap_or_else(|_| panic!("live S3 test requires NOKO_TEST_S3_ACCESS_KEY_ID"));
    assert!(
        !access_key_id.is_empty()
            && access_key_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric()),
        "NOKO_TEST_S3_ACCESS_KEY_ID must contain an access key ID"
    );
    let secret_access_key = std::env::var("NOKO_TEST_S3_SECRET_ACCESS_KEY")
        .map(|secret| SecretBytes::new(secret.into_bytes()))
        .unwrap_or_else(|_| panic!("live S3 test requires NOKO_TEST_S3_SECRET_ACCESS_KEY"));
    assert!(
        !secret_access_key.expose().is_empty()
            && secret_access_key.expose().iter().all(u8::is_ascii_graphic),
        "NOKO_TEST_S3_SECRET_ACCESS_KEY must contain a secret access key"
    );
    let region = std::env::var("NOKO_TEST_S3_REGION")
        .unwrap_or_else(|_| panic!("live S3 test requires NOKO_TEST_S3_REGION"));
    assert!(
        commercial_region(&region),
        "NOKO_TEST_S3_REGION must contain a commercial AWS region code"
    );
    let bucket = std::env::var("NOKO_TEST_S3_BUCKET")
        .unwrap_or_else(|_| panic!("live S3 test requires NOKO_TEST_S3_BUCKET"));
    let bucket = BucketName::parse(&bucket)
        .unwrap_or_else(|_| panic!("NOKO_TEST_S3_BUCKET must contain a valid test bucket name"));
    let key = ObjectKey::parse(FIXTURE_KEY).expect("valid fixed S3 fixture key");

    let directory =
        tempfile::tempdir().unwrap_or_else(|_| panic!("live S3 staging directory unavailable"));
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o700))
        .unwrap_or_else(|_| panic!("live S3 staging directory unavailable"));
    let staging_dir = directory
        .path()
        .canonicalize()
        .unwrap_or_else(|_| panic!("live S3 staging directory unavailable"));
    let backend = UpstreamBackend::new(
        UpstreamBackendConfig {
            endpoint: format!("https://s3.{region}.amazonaws.com"),
            region,
            ca_cert_path: None,
            staging_dir,
        },
        UpstreamCredentials {
            access_key_id,
            secret_access_key,
        },
        1024,
        1024,
    )
    .unwrap_or_else(|_| panic!("live S3 backend could not be configured"));

    let result = tokio::time::timeout(Duration::from_secs(15), backend.head_object(&bucket, &key))
        .await
        .unwrap_or_else(|_| panic!("live S3 HEAD timed out"));
    let metadata = match result {
        Ok(metadata) => metadata,
        Err(BackendError::AccessDenied) => panic!("live S3 HEAD access denied"),
        Err(BackendError::NoSuchKey) => panic!("live S3 fixture object missing"),
        Err(_) => panic!("live S3 HEAD could not be verified"),
    };
    assert!(
        metadata.size > 0 && metadata.etag.is_some(),
        "live S3 returned unexpected fixture object metadata"
    );
}
