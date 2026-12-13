//! Explicitly opted-in provider smoke tests. Never run by default.
use noko_ai_agents::{
    driver::httpturn::HttpxTransport,
    utilities::synthesis::{Provider, SynthesisRequest, synthesize},
};
use noko_clock::SystemClock;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

fn required(name: &str) -> String {
    std::env::var(name)
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| panic!("{name} must be supplied and nonempty"))
}

async fn smoke(provider: Provider, key: String, voice: String, base_url: &str) {
    let request = SynthesisRequest {
        provider,
        base_url: base_url.into(),
        credential: Some(key),
        text: "This is a synthetic speech test.".into(),
        voice: Some(voice),
        model: None,
        language: None,
        instructions: None,
        format: "mp3".into(),
        speaker: 0,
        max_attempts: 1,
        timeout: Duration::from_secs(20),
    };
    run_smoke(&request).await;
}

async fn run_smoke(request: &SynthesisRequest) {
    let cancel = CancellationToken::new();
    let _guard = cancel.clone().drop_guard();
    let audio = tokio::time::timeout(
        Duration::from_secs(20),
        synthesize(request, &HttpxTransport::new(), &SystemClock, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live synthesis timed out"))
    .unwrap_or_else(|_| panic!("live synthesis failed"));
    assert!(!audio.is_empty(), "live synthesis returned empty audio");
}

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_OPENAI_TTS=1 and dedicated test credentials; incurs cost"]
async fn live_openai_tts() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_OPENAI_TTS").as_deref() == Ok("1"),
        "live OpenAI TTS requires NOKO_TEST_LIVE_OPENAI_TTS=1"
    );
    smoke(
        Provider::OpenAi,
        required("NOKO_TEST_OPENAI_TTS_API_KEY"),
        "alloy".into(),
        "https://api.openai.com/v1",
    )
    .await;
}

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_ELEVENLABS_TTS=1 and dedicated test credentials; incurs cost"]
async fn live_elevenlabs_tts() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_ELEVENLABS_TTS").as_deref() == Ok("1"),
        "live ElevenLabs TTS requires NOKO_TEST_LIVE_ELEVENLABS_TTS=1"
    );
    smoke(
        Provider::ElevenLabs,
        required("NOKO_TEST_ELEVENLABS_TTS_API_KEY"),
        required("NOKO_TEST_ELEVENLABS_TTS_VOICE"),
        "https://api.elevenlabs.io",
    )
    .await;
}

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_VOICEVOX_TTS=1 and a trusted test endpoint"]
async fn live_voicevox_tts() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_VOICEVOX_TTS").as_deref() == Ok("1"),
        "live VoiceVox TTS requires NOKO_TEST_LIVE_VOICEVOX_TTS=1"
    );
    let request = SynthesisRequest {
        provider: Provider::Voicevox,
        base_url: required("NOKO_TEST_VOICEVOX_TTS_ENDPOINT"),
        credential: None,
        text: "This is a synthetic speech test.".into(),
        voice: None,
        model: None,
        language: None,
        instructions: None,
        format: "wav".into(),
        speaker: 0,
        max_attempts: 1,
        timeout: Duration::from_secs(20),
    };
    run_smoke(&request).await;
}
