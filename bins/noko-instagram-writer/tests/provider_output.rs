#![cfg(feature = "mock-provider")]

use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn provider_response_cannot_echo_access_token_to_binary_output() {
    let server = MockServer::start().await;
    let secret = "synthetic-instagram-token-2947";
    Mock::given(method("DELETE"))
        .and(path("/v26.0/123"))
        .and(header("authorization", format!("Bearer {secret}")))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "message": format!("before {secret} after")
        })))
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.toml");
    std::fs::write(&config, "default_credential = \"one\"\n[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"write\"\naccess_token_ref = \"env:TEST_TOKEN\"\n").unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-instagram-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_INSTAGRAM_MOCK_ORIGIN", server.uri())
        .env("TEST_TOKEN", secret)
        .arg("--config")
        .arg(config)
        .args(["moderate", "delete", "123", "--yes"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.contains("[REDACTED]"));
    assert!(!stdout.contains(secret));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(secret));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn redaction_failure_exits_two() {
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/v26.0/123"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"message": "R"})))
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("config.toml");
    std::fs::write(&config, "default_credential = \"one\"\n[[credentials]]\nid = \"one\"\nprovider = \"meta-instagram\"\naccess_mode = \"write\"\naccess_token_ref = \"env:TEST_TOKEN\"\n").unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-instagram-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_INSTAGRAM_MOCK_ORIGIN", server.uri())
        .env("TEST_TOKEN", "R")
        .arg("--config")
        .arg(config)
        .args(["moderate", "delete", "123", "--yes"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
}
