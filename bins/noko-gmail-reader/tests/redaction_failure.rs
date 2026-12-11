#![forbid(unsafe_code)]

use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

#[tokio::test(flavor = "multi_thread")]
async fn provider_output_redaction_failure_exits_two_without_stdout() {
    let home = tempfile::tempdir().unwrap();
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"id":"R"})))
        .expect(1)
        .mount(&server)
        .await;
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-gmail-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_GMAIL_ACCESS_TOKEN", "R")
        .env("NOKO_GMAIL_TEST_API_ORIGIN", server.uri())
        .args(["graphql", "query", "{ message(id: \"abc\") }"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(output.stdout.is_empty());
}
