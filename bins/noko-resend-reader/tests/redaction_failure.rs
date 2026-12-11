#![forbid(unsafe_code)]

use std::process::Command;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn destroyed_provider_response_exits_two_without_printing_response() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains"))
        .respond_with(ResponseTemplate::new(200).set_body_raw("null", "application/json"))
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-resend-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("RESEND_BASE_URL", server.uri())
        .env("RESEND_API_KEY", "null")
        .args(["domains", "list"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8(output.stderr).unwrap(),
        "Response redaction failed\n"
    );
}
