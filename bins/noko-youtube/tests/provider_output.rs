#![cfg(feature = "mock-provider")]

use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path},
};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn video_upload_dispatches_description_and_media() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/youtube/v3/channels"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"items": [{"id": "channel"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/upload/youtube/v3/videos"))
        .and(body_json(
            serde_json::json!({"snippet": {"title": "title", "description": "description"}}),
        ))
        .respond_with(ResponseTemplate::new(200).insert_header(
            "location",
            "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=test",
        ))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path("/upload/youtube/v3/videos"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"id":"uploaded"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let video = home.path().join("video.mp4");
    std::fs::write(&video, b"synthetic video").unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_YOUTUBE_MOCK_ORIGIN", server.uri())
        .env("YOUTUBE_GATEWAY_ACCESS_TOKEN", "synthetic-token")
        .args([
            "video-upload",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "channel",
            "--title",
            "title",
            "--description",
            "description",
            "--media-type",
            "video/mp4",
            "--file",
        ])
        .arg(video)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(response["id"], "uploaded");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn provider_response_cannot_echo_access_token_to_binary_output() {
    let server = MockServer::start().await;
    let secret = "synthetic-access-token-2947";
    Mock::given(method("GET"))
        .and(path("/youtube/v3/subscriptions"))
        .and(header("authorization", format!("Bearer {secret}")))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "items": [{"description": format!("before {secret} after")}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_YOUTUBE_MOCK_ORIGIN", server.uri())
        .env("YOUTUBE_GATEWAY_ACCESS_TOKEN", secret)
        .arg("list")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8(output.stdout).unwrap();
    let parsed: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert!(
        parsed["items"][0]["description"]
            .as_str()
            .unwrap()
            .contains("[REDACTED]")
    );
    assert!(!stdout.contains(secret));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(secret));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn redaction_failure_exits_two() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/youtube/v3/subscriptions"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"items": [{"description": "R"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko-youtube"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .env("NOKO_YOUTUBE_MOCK_ORIGIN", server.uri())
        .env("YOUTUBE_GATEWAY_ACCESS_TOKEN", "R")
        .arg("list")
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
}
