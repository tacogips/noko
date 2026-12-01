//! Offline production transcription contracts for JSON-based providers.
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_ai_agents::{
    core::{EnvMap, Vendor},
    driver::httpturn::HttpxTransport,
    utilities::transcription::{
        TranscriptionError, TranscriptionFailureKind, TranscriptionRequest, transcribe,
    },
};
use noko_clock::SystemClock;
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const KEY: &str = "synthetic-transcription-key";
const AUDIO: &[u8] = b"synthetic audio bytes\0\xff";
const INSTRUCTION: &str = "Transcribe the audio verbatim. Return only the transcription, without commentary, formatting, or translation.";

async fn exercise(
    vendor: Vendor,
    response: ResponseTemplate,
) -> Result<String, TranscriptionError> {
    let server = MockServer::start().await;
    let (endpoint, expected) = match vendor {
        Vendor::Gemini => (
            "/v1/models/fixture-model:generateContent",
            json!({"contents":[{"parts":[{"inline_data":{"mime_type":"audio/wav","data":STANDARD.encode(AUDIO)}},{"text":INSTRUCTION}]}]}),
        ),
        Vendor::OpenRouter => (
            "/v1/chat/completions",
            json!({"model":"fixture-model","messages":[{"role":"user","content":[{"type":"text","text":INSTRUCTION},{"type":"input_audio","input_audio":{"data":STANDARD.encode(AUDIO),"format":"wav"}}]}]}),
        ),
        _ => panic!("unsupported fixture vendor"),
    };
    Mock::given(method("POST"))
        .and(path(endpoint))
        .respond_with(response)
        .expect(1)
        .mount(&server)
        .await;
    let audio = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(audio.path(), AUDIO).unwrap();
    let request = TranscriptionRequest {
        vendor,
        protocol_version: "1.0".into(),
        timeout: Duration::from_secs(5),
        audio_path: audio.path().into(),
        mime_type: "audio/wav".into(),
        model: Some("fixture-model".into()),
        base_url: Some(format!("{}/v1", server.uri())),
        api_key_env: Some("FIXTURE_KEY".into()),
        env: EnvMap::from([("FIXTURE_KEY".into(), KEY.into())]),
    };
    let result = transcribe(
        request,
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
    assert_eq!(
        request
            .headers
            .get("content-type")
            .unwrap()
            .to_str()
            .unwrap(),
        "application/json"
    );
    match vendor {
        Vendor::Gemini => {
            assert_eq!(
                request
                    .headers
                    .get("x-goog-api-key")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                KEY
            );
            assert!(!request.headers.contains_key("authorization"));
        }
        Vendor::OpenRouter => {
            assert_eq!(
                request
                    .headers
                    .get("authorization")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                format!("Bearer {KEY}")
            );
            assert!(!request.headers.contains_key("x-goog-api-key"));
        }
        _ => unreachable!(),
    }
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&request.body).unwrap(),
        expected
    );
    result.map(|transcript| transcript.text)
}

#[tokio::test]
async fn json_transcription_posts_audio_and_decodes_provider_responses() {
    for (vendor, response) in [
        (
            Vendor::Gemini,
            json!({"candidates":[{"content":{"parts":[{"text":"synthetic "},{"text":"transcript"}]}}]}),
        ),
        (
            Vendor::OpenRouter,
            json!({"choices":[{"message":{"content":"synthetic transcript"}}]}),
        ),
    ] {
        assert_eq!(
            exercise(vendor, ResponseTemplate::new(200).set_body_json(response))
                .await
                .unwrap(),
            "synthetic transcript"
        );
    }
}

#[tokio::test]
async fn json_transcription_bounds_and_redacts_provider_errors() {
    for vendor in [Vendor::Gemini, Vendor::OpenRouter] {
        let response = json!({"error":{"status":"RESOURCE_EXHAUSTED","message":format!("{KEY} {}", "x".repeat(20_000))}});
        let error = exercise(
            vendor,
            ResponseTemplate::new(429)
                .insert_header("retry-after", "999999")
                .set_body_json(response),
        )
        .await
        .unwrap_err();
        assert_eq!(error.kind, TranscriptionFailureKind::RateLimited);
        assert_eq!(error.status, Some(429));
        assert_eq!(error.retry_after_secs, Some(86_400));
        assert!(error.excerpt.len() <= 500);
        assert!(error.raw_body.len() <= 16_384);
        assert!(!error.excerpt.contains(KEY));
        assert!(!error.raw_body.contains(KEY));
    }
}
