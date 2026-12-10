#![cfg(feature = "mock-provider")]
#![forbid(unsafe_code)]

use std::process::Command;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::any};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mock_origin_rejects_unsafe_urls_before_dispatch() {
    let server = MockServer::start().await;
    Mock::given(any())
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let base = server.uri();
    for origin in [
        "http://example.invalid".to_owned(),
        base.replacen("http://", "http://user@", 1),
        format!("{base}?x=1"),
        format!("{base}#fragment"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("YOUTUBE_GATEWAY_ACCESS_TOKEN", "synthetic-token")
            .env("NOKO_YOUTUBE_MOCK_ORIGIN", &origin)
            .arg("list")
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1), "{origin}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains("invalid mock provider origin"));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}
