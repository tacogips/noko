//! Synthetic loopback coverage for the real HTTP synthesis transport.
use noko_ai_agents::{
    driver::httpturn::HttpxTransport,
    utilities::synthesis::{Provider, SynthesisRequest, synthesize, validate_base_url},
};
use noko_clock::SystemClock;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

fn request(provider: Provider, base_url: String) -> SynthesisRequest {
    SynthesisRequest {
        provider,
        base_url,
        credential: Some("synthetic-key".into()),
        text: "fixture text".into(),
        voice: Some("voice1".into()),
        model: None,
        language: None,
        instructions: None,
        format: if provider == Provider::Voicevox {
            "wav"
        } else {
            "mp3"
        }
        .into(),
        speaker: 1,
        max_attempts: 1,
        timeout: Duration::from_secs(5),
    }
}
async fn run(
    req: &SynthesisRequest,
) -> Result<Vec<u8>, noko_ai_agents::utilities::synthesis::SynthesisError> {
    synthesize(
        req,
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
}
#[tokio::test]
async fn openai_actual_wire_and_redacted_failure() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/audio/speech"))
        .and(header("authorization", "Bearer synthetic-key"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "audio/mpeg")
                .set_body_bytes(b"ID3fixture".to_vec()),
        )
        .expect(1)
        .mount(&server)
        .await;
    let req = request(Provider::OpenAi, format!("{}/v1", server.uri()));
    assert_eq!(run(&req).await.unwrap(), b"ID3fixture");
    let received = server.received_requests().await.unwrap();
    let body: serde_json::Value = serde_json::from_slice(&received[0].body).unwrap();
    assert_eq!(
        body,
        serde_json::json!({"model":"gpt-4o-mini-tts","voice":"voice1","input":"fixture text","response_format":"mp3"})
    );
}
#[tokio::test]
async fn elevenlabs_actual_wire() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/text-to-speech/voice1"))
        .and(query_param("output_format", "mp3_44100_128"))
        .and(header("xi-api-key", "synthetic-key"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "audio/mpeg")
                .set_body_bytes(b"ID3fixture".to_vec()),
        )
        .expect(1)
        .mount(&server)
        .await;
    let req = request(Provider::ElevenLabs, server.uri());
    assert_eq!(run(&req).await.unwrap(), b"ID3fixture");
    let received = server.received_requests().await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&received[0].body).unwrap(),
        serde_json::json!({"text":"fixture text", "model_id":"eleven_multilingual_v2"})
    );
}
#[tokio::test]
async fn voicevox_actual_two_step_wire() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/audio_query"))
        .and(query_param("text", "fixture text"))
        .and(query_param("speaker", "1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"fixture":1})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/synthesis"))
        .and(query_param("speaker", "1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "audio/wav")
                .set_body_bytes(b"RIFFfixtureWAVE".to_vec()),
        )
        .expect(1)
        .mount(&server)
        .await;
    assert_eq!(
        run(&request(Provider::Voicevox, server.uri()))
            .await
            .unwrap(),
        b"RIFFfixtureWAVE"
    );
    let received = server.received_requests().await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&received[1].body).unwrap(),
        serde_json::json!({"fixture":1})
    );
}
#[tokio::test]
async fn redirects_bad_content_and_cancel_are_rejected_without_disclosure() {
    for response in [
        ResponseTemplate::new(307).insert_header("location", "http://example.invalid/"),
        ResponseTemplate::new(401).set_body_string("synthetic-key"),
        ResponseTemplate::new(200)
            .insert_header("content-type", "application/json")
            .set_body_string("synthetic-key"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let error = run(&request(Provider::OpenAi, server.uri()))
            .await
            .unwrap_err();
        assert!(!error.to_string().contains("synthetic-key"));
    }
    let token = CancellationToken::new();
    token.cancel();
    let req = request(Provider::OpenAi, "http://127.0.0.1:1".into());
    assert!(
        synthesize(&req, &HttpxTransport::new(), &SystemClock, &token)
            .await
            .is_err()
    );
    assert!(validate_base_url("http://example.com/v1").is_err());
    assert!(validate_base_url("https://user:secret@example.com").is_err());
}

#[tokio::test]
async fn retry_after_rate_limit_and_oversized_body() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let server = MockServer::start().await;
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = calls.clone();
    Mock::given(method("POST"))
        .respond_with(move |_: &wiremock::Request| {
            if seen.fetch_add(1, Ordering::SeqCst) == 0 {
                ResponseTemplate::new(429).insert_header("retry-after", "0")
            } else {
                ResponseTemplate::new(200)
                    .insert_header("content-type", "audio/mpeg")
                    .set_body_bytes(b"ID3fixture".to_vec())
            }
        })
        .expect(2)
        .mount(&server)
        .await;
    let mut req = request(Provider::OpenAi, server.uri());
    req.max_attempts = 2;
    assert_eq!(run(&req).await.unwrap(), b"ID3fixture");
    assert_eq!(calls.load(Ordering::SeqCst), 2);

    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("content-type", "audio/mpeg")
                .set_body_bytes(vec![0_u8; 25_000_001]),
        )
        .expect(1)
        .mount(&server)
        .await;
    assert!(run(&request(Provider::OpenAi, server.uri())).await.is_err());
}

#[tokio::test]
async fn in_flight_cancellation_stops_waiting_for_transport() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_delay(Duration::from_secs(4))
                .insert_header("content-type", "audio/mpeg")
                .set_body_bytes(b"ID3fixture".to_vec()),
        )
        .expect(1)
        .mount(&server)
        .await;
    let req = request(Provider::OpenAi, server.uri());
    let token = CancellationToken::new();
    let cancel = token.clone();
    let transport = HttpxTransport::new();
    let result = tokio::join!(
        synthesize(&req, &transport, &SystemClock, &token),
        async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            cancel.cancel();
        }
    );
    assert!(result.0.is_err());
}
