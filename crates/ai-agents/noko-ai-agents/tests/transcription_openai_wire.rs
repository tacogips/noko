//! Synthetic loopback coverage for the production OpenAI transcription transport.

use std::time::Duration;

use noko_ai_agents::{
    core::{EnvMap, Vendor},
    driver::httpturn::HttpxTransport,
    utilities::transcription::{TranscriptionFailureKind, TranscriptionRequest, transcribe},
};
use noko_clock::SystemClock;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

const KEY: &str = "synthetic-transcription-key";
const AUDIO: &[u8] = b"synthetic audio bytes\0\xff";

async fn exercise(
    response: ResponseTemplate,
) -> Result<String, noko_ai_agents::utilities::transcription::TranscriptionError> {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/audio/transcriptions"))
        .and(header("authorization", format!("Bearer {KEY}")))
        .respond_with(response)
        .expect(1)
        .mount(&server)
        .await;
    let audio = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(audio.path(), AUDIO).unwrap();
    let req = TranscriptionRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        timeout: Duration::from_secs(5),
        audio_path: audio.path().into(),
        mime_type: "audio/wav".into(),
        model: Some("whisper-1".into()),
        base_url: Some(format!("{}/v1", server.uri())),
        api_key_env: Some("FIXTURE_KEY".into()),
        env: EnvMap::from([("FIXTURE_KEY".into(), KEY.into())]),
    };
    let result = transcribe(
        req,
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;
    let requests = server.received_requests().await.unwrap();
    let [request] = requests.as_slice() else {
        panic!("expected one request")
    };
    assert!(request.url.query().is_none());
    assert!(!request.headers.contains_key("cookie"));
    let content_type = request
        .headers
        .get("content-type")
        .unwrap()
        .to_str()
        .unwrap();
    let boundary = content_type
        .strip_prefix("multipart/form-data; boundary=")
        .unwrap();
    assert!(!boundary.is_empty());
    let mut expected = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n").into_bytes();
    expected.extend_from_slice(AUDIO);
    expected.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    assert_eq!(request.body, expected);
    result.map(|transcript| transcript.text)
}

#[tokio::test]
async fn transcription_posts_multipart_and_decodes_response() {
    let result = exercise(
        ResponseTemplate::new(200)
            .set_body_json(serde_json::json!({"text": "synthetic transcript"})),
    )
    .await
    .unwrap();
    assert_eq!(result, "synthetic transcript");
}

#[tokio::test]
async fn transcription_classifies_rate_limit_and_redacts_key() {
    let error = exercise(
        ResponseTemplate::new(429)
            .insert_header("retry-after", "3")
            .set_body_json(
                serde_json::json!({"error": {"type": "rate_limit_error", "message": KEY}}),
            ),
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind, TranscriptionFailureKind::RateLimited);
    assert_eq!(error.status, Some(429));
    assert_eq!(error.retry_after_secs, Some(3));
    assert!(!error.raw_body.contains(KEY));
    assert!(!error.excerpt.contains(KEY));
}

#[tokio::test]
async fn transcription_refuses_redirects() {
    let error =
        exercise(ResponseTemplate::new(307).insert_header("location", "/unexpected-follow"))
            .await
            .unwrap_err();
    assert_eq!(error.kind, TranscriptionFailureKind::Transport);
}
