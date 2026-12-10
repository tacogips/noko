#![cfg(feature = "loopback-test")]

use std::process::Command;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test(flavor = "multi_thread")]
async fn provider_scalar_collision_fails_closed() {
    let home = tempfile::tempdir().unwrap();
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v1/projects/fixture/locations/us/processors"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(r#"{"value":1}"#, "application/json"))
        .expect(1)
        .mount(&server)
        .await;
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-document-ocr"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_GOOGLE_DOCUMENT_OCR_ACCESS_TOKEN", "1")
        .env("NOKO_GOCR_TEST_LOOPBACK", server.uri())
        .args([
            "reader",
            "projects.locations.processors.list",
            "--param",
            "parent=projects/fixture/locations/us",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(output.stdout.is_empty(), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("REDACTION_FAILURE"),
        "{output:?}"
    );
}
