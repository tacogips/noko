#![cfg(feature = "mock-provider")]

use std::process::Command;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test(flavor = "multi_thread")]
async fn standalone_alarm_create_sends_automation_with_input() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/osa"))
        .respond_with(ResponseTemplate::new(200).set_body_string("ok"))
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir(home.path().join("cache")).unwrap();
    let config = home.path().join("config.toml");
    std::fs::write(&config, "").unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-apple"))
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_APPLE_CACHE_DIR", home.path().join("cache"))
        .env("NOKO_APPLE_MOCK_ORIGIN", server.uri())
        .arg("--config")
        .arg(&config)
        .args([
            "graphql",
            "--query",
            "mutation { createAlarm(input: {label: \"Synthetic Wake\", time: \"08:15\"}) }",
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let requests = server.received_requests().await.unwrap();
    let body = std::str::from_utf8(&requests[0].body).unwrap();
    assert!(body.contains("Synthetic Wake"), "{body}");
    assert!(body.contains("08:15"), "{body}");
    assert!(body.contains("appleGatewayWillWrite();"), "{body}");
}
