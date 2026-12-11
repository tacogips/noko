#![cfg(feature = "mock-provider")]
#![forbid(unsafe_code)]

use std::os::unix::fs::PermissionsExt;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn redaction_failure_exits_two() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"code":0,"request_id":"1","data":{"list":[{"advertiser_id":"123","name":"R"}]}})))
        .expect(1).mount(&server).await;
    let home = tempfile::tempdir().unwrap();
    let config = home.path().join("profiles.json");
    std::fs::write(&config, serde_json::json!({"schemaVersion":1,"profiles":[{"id":"test","capability":"reader","apiVersion":"v1.3","accessTokenEnvironmentVariable":"TEST_TOKEN","advertiserIds":["123"],"operations":["campaigns.list"]}]}).to_string()).unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-tiktok-business-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_TIKTOK_MOCK_ORIGIN", server.uri())
        .env("NOKO_TIKTOK_BUSINESS_CONFIG", config)
        .env("TEST_TOKEN", "R")
        .args([
            "campaigns.list",
            "--profile",
            "test",
            "--advertiser-id",
            "123",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
}
