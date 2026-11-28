use noko_ai_agents::{
    core::{EnvMap, RetryPolicy, Vendor},
    driver::httpturn::{
        BufferedHttpResponse, DispatchStage, HttpRequest, StreamingHttpResponse,
        StreamingHttpTransport, TransportFailure,
    },
    executor::BoxFuture,
    utilities::{
        decisions::{DecisionKind, DecisionRequest, decide},
        models::{ListModelsRequest, PricingMode, list_models},
        transcription::{TranscriptionFailureKind, classify_transcription_failure},
    },
};
use noko_clock::SystemClock;
use proptest::prelude::*;
use std::sync::{
    Mutex,
    atomic::{AtomicUsize, Ordering},
};
use tokio_util::sync::CancellationToken;

struct Mock {
    calls: AtomicUsize,
    responses: Mutex<Vec<Result<BufferedHttpResponse, TransportFailure>>>,
}
impl StreamingHttpTransport for Mock {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.responses.lock().unwrap().remove(0)
        })
    }
    fn send_streaming<'a>(
        &'a self,
        _: HttpRequest,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async { unreachable!() })
    }
}
fn mock(responses: Vec<Result<BufferedHttpResponse, TransportFailure>>) -> Mock {
    Mock {
        calls: AtomicUsize::new(0),
        responses: Mutex::new(responses),
    }
}
fn response(status: u16, body: &str) -> Result<BufferedHttpResponse, TransportFailure> {
    Ok(BufferedHttpResponse {
        status,
        headers: Default::default(),
        body: body.as_bytes().to_vec(),
    })
}
fn decision() -> DecisionRequest {
    DecisionRequest {
        protocol_version: "1.0".into(),
        model: "test".into(),
        prompt: "test".into(),
        kind: DecisionKind::Choice {
            options: vec!["a".into(), "b".into()],
        },
        base_url: None,
        api_key_env: None,
        safe_method: true,
        retry: RetryPolicy {
            max_attempts: 3,
            initial_delay_ms: 0,
            max_delay_ms: 0,
        },
        env: EnvMap::default(),
    }
}
proptest! { #[test] fn classification_matches_formal(t in any::<bool>(), q in any::<bool>(), r in any::<bool>(), status in prop_oneof![Just(401u16), Just(403u16), Just(429u16), 400u16..500, 500u16..600, any::<u16>()]) { let expected = if t { TranscriptionFailureKind::Transport } else if q { TranscriptionFailureKind::QuotaExhausted } else if r || status == 429 { TranscriptionFailureKind::RateLimited } else if status == 401 || status == 403 { TranscriptionFailureKind::AuthFailed } else if (500..=599).contains(&status) { TranscriptionFailureKind::ServerError } else if (400..=499).contains(&status) { TranscriptionFailureKind::InvalidRequest } else { TranscriptionFailureKind::Unknown }; prop_assert_eq!(classify_transcription_failure(t,q,r,status), expected); } }
#[tokio::test]
async fn decisions_retry_only_safe_pre_dispatch() {
    let failure = || {
        Err(TransportFailure::Transport {
            stage: DispatchStage::BeforeSend,
            bytes_written: false,
            message: String::new(),
        })
    };
    let m = mock(vec![failure(), response(200, r#"{"value":"a"}"#)]);
    assert_eq!(
        decide(decision(), &m, &SystemClock, &CancellationToken::new())
            .await
            .unwrap()
            .value,
        "a"
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
    let mut req = decision();
    req.safe_method = false;
    let m = mock(vec![failure()]);
    assert!(
        decide(req, &m, &SystemClock, &CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
}
#[tokio::test]
async fn decisions_reject_invalid_shape_and_response() {
    let m = mock(vec![response(200, r#"{"value":"outside"}"#)]);
    let mut req = decision();
    req.kind = DecisionKind::Score { min: 1.0, max: 1.0 };
    assert!(
        decide(req, &m, &SystemClock, &CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
    assert!(
        decide(decision(), &m, &SystemClock, &CancellationToken::new())
            .await
            .is_err()
    );
}
#[tokio::test]
async fn models_reject_cli_before_io_and_apply_embedded_prices() {
    let m = mock(vec![response(200, r#"{"data":[{"id":"gpt-4o"}]}"#)]);
    let mut req = ListModelsRequest {
        vendor: Vendor::Codex,
        protocol_version: "1.0".into(),
        base_url: None,
        api_key_env: None,
        pricing_mode: PricingMode::Offline,
        env: EnvMap::default(),
    };
    assert!(
        list_models(req.clone(), &m, &SystemClock, &CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
    req.vendor = Vendor::OpenAi;
    assert!(
        list_models(req, &m, &SystemClock, &CancellationToken::new())
            .await
            .unwrap()[0]
            .pricing
            .is_some()
    );
}

#[tokio::test]
async fn transcription_validation_precedes_file_io_and_scrubs_full_error() {
    use noko_ai_agents::utilities::transcription::{TranscriptionRequest, transcribe};
    let file = tempfile::NamedTempFile::new().unwrap();
    let mut req = TranscriptionRequest {
        vendor: Vendor::Codex,
        protocol_version: "bad".into(),
        timeout: std::time::Duration::ZERO,
        audio_path: file.path().into(),
        mime_type: "bad".into(),
        model: None,
        base_url: None,
        api_key_env: None,
        env: EnvMap::default(),
    };
    let m = mock(vec![]);
    let token = CancellationToken::new();
    let error = transcribe(req.clone(), &m, &SystemClock, &token)
        .await
        .unwrap_err();
    assert_eq!(error.code, -32021);
    req.vendor = Vendor::OpenAi;
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &token)
            .await
            .unwrap_err()
            .excerpt
            .contains("protocol")
    );
    req.protocol_version = "1.0".into();
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &token)
            .await
            .unwrap_err()
            .excerpt
            .contains("timeout")
    );
    req.timeout = std::time::Duration::from_secs(1);
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &token)
            .await
            .unwrap_err()
            .excerpt
            .contains("credential")
    );
    let secret = "abcdefghijklmnopqrstuvwxyz123456";
    req.env.insert("OPENAI_API_KEY".into(), secret.into());
    token.cancel();
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &token)
            .await
            .unwrap_err()
            .excerpt
            .contains("cancelled")
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
    req.mime_type = "audio/wav".into();
    let body = format!(
        "{}{}{}{}",
        "x".repeat(495),
        secret,
        "y".repeat(15843),
        secret
    );
    let m = mock(vec![response(429, &body)]);
    let error = transcribe(req, &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(error.kind, TranscriptionFailureKind::RateLimited);
    assert!(!error.excerpt.contains(secret));
    assert!(!error.raw_body.contains(secret));
    assert!(!error.excerpt.contains("abcde"));
    assert!(!error.raw_body.contains("abcdefghijklmnopqrstuvwxyz"));
    for len in 1..=14 {
        assert!(
            !error.raw_body.contains(&secret[..len]),
            "raw body leaked a secret prefix of length {len}"
        );
    }
    assert_eq!(error.raw_body.matches("[REDACTED]").count(), 2);
    assert!(error.excerpt.len() <= 500 && error.raw_body.len() <= 16_384);
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn transcription_uses_vendor_wire_formats() {
    use noko_ai_agents::utilities::transcription::{TranscriptionRequest, transcribe};
    struct Capture {
        request: Mutex<Option<HttpRequest>>,
        response: &'static str,
    }
    impl StreamingHttpTransport for Capture {
        fn send_buffered<'a>(
            &'a self,
            request: HttpRequest,
            _: u64,
            _: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
            Box::pin(async move {
                assert!(self.request.lock().unwrap().replace(request).is_none());
                response(200, self.response)
            })
        }
        fn send_streaming<'a>(
            &'a self,
            _: HttpRequest,
            _: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
            Box::pin(async { unreachable!() })
        }
    }
    let file = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(file.path(), b"audio").unwrap();
    for (vendor, model, endpoint, reply) in [
        (
            Vendor::OpenAi,
            "whisper-1",
            "/audio/transcriptions",
            r#"{"text":"hello"}"#,
        ),
        (
            Vendor::Gemini,
            "gemini-model",
            "/models/gemini-model:generateContent",
            r#"{"candidates":[{"content":{"parts":[{"text":"hel"},{"text":"lo"}]}}]}"#,
        ),
        (
            Vendor::OpenRouter,
            "audio/model",
            "/chat/completions",
            r#"{"choices":[{"message":{"content":"hello"}}]}"#,
        ),
    ] {
        let mut env = EnvMap::default();
        env.insert("TEST_KEY".into(), "secret123".into());
        let req = TranscriptionRequest {
            vendor,
            protocol_version: "1.0".into(),
            timeout: std::time::Duration::from_secs(2),
            audio_path: file.path().into(),
            mime_type: "audio/wav".into(),
            model: Some(model.into()),
            base_url: Some("https://example.test/v1".into()),
            api_key_env: Some("TEST_KEY".into()),
            env,
        };
        let capture = Capture {
            request: Mutex::new(None),
            response: reply,
        };
        assert_eq!(
            transcribe(req, &capture, &SystemClock, &CancellationToken::new())
                .await
                .unwrap()
                .text,
            "hello"
        );
        let request = capture.request.lock().unwrap().take().unwrap();
        assert!(request.url.ends_with(endpoint));
        let body = String::from_utf8(request.body.to_vec()).unwrap();
        if vendor == Vendor::OpenAi {
            assert!(body.contains("whisper-1") && body.contains("audio"));
            assert!(
                request.headers[http::header::CONTENT_TYPE]
                    .to_str()
                    .unwrap()
                    .starts_with("multipart/form-data")
            );
        } else {
            let json: serde_json::Value = serde_json::from_str(&body).unwrap();
            if vendor == Vendor::Gemini {
                assert_eq!(
                    json.pointer("/contents/0/parts/0/inline_data/data")
                        .unwrap(),
                    "YXVkaW8="
                );
            } else {
                assert_eq!(
                    json.pointer("/messages/0/content/1/input_audio/data")
                        .unwrap(),
                    "YXVkaW8="
                );
            }
        }
    }
}

#[tokio::test]
async fn decisions_never_replay_written_or_http_failures() {
    use noko_ai_agents::core::AgentError;
    let m = mock(vec![Err(TransportFailure::Transport {
        stage: DispatchStage::Sending,
        bytes_written: true,
        message: "lost".into(),
    })]);
    assert!(matches!(
        decide(decision(), &m, &SystemClock, &CancellationToken::new()).await,
        Err(AgentError::Transport {
            code: -32030,
            unknown_outcome: true,
            ..
        })
    ));
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
    for status in [429, 500] {
        let m = mock(vec![response(status, "failed")]);
        assert!(
            decide(decision(), &m, &SystemClock, &CancellationToken::new())
                .await
                .is_err()
        );
        assert_eq!(m.calls.load(Ordering::SeqCst), 1);
    }
    let mut req = decision();
    req.kind = DecisionKind::Noul;
    let m = mock(vec![response(200, r#"{"value":0.9}"#)]);
    assert!(
        decide(req, &m, &SystemClock, &CancellationToken::new())
            .await
            .is_ok()
    );
}

#[tokio::test]
async fn pricing_uses_cache_legacy_remote_and_fallback_in_order() {
    let root = tempfile::tempdir().unwrap();
    let current = root.path().join("noko-ai-agents");
    let legacy = root.path().join("agent-gateway");
    std::fs::create_dir(&current).unwrap();
    std::fs::create_dir(&legacy).unwrap();
    let price = |input: f64| {
        format!(
            r#"{{"sample":{{"input_cost_per_token":{input},"output_cost_per_token":0.000002}}}}"#
        )
    };
    std::fs::write(current.join("model-prices.json"), price(0.000003)).unwrap();
    std::fs::write(legacy.join("model-prices.json"), price(0.000004)).unwrap();
    let mut env = EnvMap::default();
    env.insert(
        "XDG_CACHE_HOME".into(),
        root.path().to_str().unwrap().into(),
    );
    let req = ListModelsRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        base_url: None,
        api_key_env: None,
        pricing_mode: PricingMode::Auto,
        env,
    };
    let m = mock(vec![response(200, r#"{"data":[{"id":"sample"}]}"#)]);
    let result = list_models(req.clone(), &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(
        result[0].pricing.as_ref().unwrap().input_per_million_usd,
        3.0
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
    std::fs::remove_file(current.join("model-prices.json")).unwrap();
    let m = mock(vec![response(200, r#"{"data":[{"id":"sample"}]}"#)]);
    let result = list_models(req.clone(), &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(
        result[0].pricing.as_ref().unwrap().input_per_million_usd,
        4.0
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
    std::fs::remove_file(legacy.join("model-prices.json")).unwrap();
    let remote = price(0.000005);
    let m = mock(vec![
        response(200, r#"{"data":[{"id":"sample"}]}"#),
        response(200, &remote),
    ]);
    let result = list_models(req.clone(), &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result[0].pricing.as_ref().unwrap().source, "litellm");
    assert_eq!(m.calls.load(Ordering::SeqCst), 2);
    assert!(current.join("model-prices.json").exists());
    std::fs::write(current.join("model-prices.json"), r#"{"gpt-4o":{}}"#).unwrap();
    let m = mock(vec![
        response(200, r#"{"data":[{"id":"gpt-4o"},{"id":"unknown"}]}"#),
        Err(TransportFailure::BodyIo("offline".into())),
    ]);
    let result = list_models(req, &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result[0].pricing.as_ref().unwrap().source, "embedded");
    assert!(result[1].pricing.is_none());
}

#[tokio::test]
async fn transcription_rejects_large_file_before_mime_and_network() {
    use noko_ai_agents::utilities::transcription::{TranscriptionRequest, transcribe};
    let file = tempfile::NamedTempFile::new().unwrap();
    file.as_file().set_len(25_000_001).unwrap();
    let mut env = EnvMap::default();
    env.insert("OPENAI_API_KEY".into(), "token".into());
    let mut req = TranscriptionRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        timeout: std::time::Duration::from_secs(1),
        audio_path: file.path().into(),
        mime_type: "invalid".into(),
        model: None,
        base_url: None,
        api_key_env: None,
        env,
    };
    let m = mock(vec![]);
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &CancellationToken::new())
            .await
            .unwrap_err()
            .excerpt
            .contains("file")
    );
    file.as_file().set_len(0).unwrap();
    assert!(
        transcribe(req.clone(), &m, &SystemClock, &CancellationToken::new())
            .await
            .unwrap_err()
            .excerpt
            .contains("MIME")
    );
    req.audio_path = file.path().join("missing");
    assert!(
        transcribe(req, &m, &SystemClock, &CancellationToken::new())
            .await
            .unwrap_err()
            .excerpt
            .contains("file")
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
}
#[tokio::test]
async fn models_propagate_redirect_and_size_limit_failures() {
    let req = ListModelsRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        base_url: None,
        api_key_env: None,
        pricing_mode: PricingMode::Off,
        env: EnvMap::default(),
    };
    for failure in [
        TransportFailure::RedirectRefused { status: 302 },
        TransportFailure::BodyTooLarge { limit: 67_108_864 },
    ] {
        let m = mock(vec![Err(failure)]);
        assert!(
            list_models(req.clone(), &m, &SystemClock, &CancellationToken::new())
                .await
                .is_err()
        );
        assert_eq!(m.calls.load(Ordering::SeqCst), 1);
    }
}

#[tokio::test]
async fn decision_retry_matrix_and_invalid_inputs() {
    use noko_ai_agents::core::AgentError;
    for stage in [
        DispatchStage::BeforeSend,
        DispatchStage::Sending,
        DispatchStage::Response,
    ] {
        for written in [false, true] {
            for safe in [false, true] {
                let mut req = decision();
                req.safe_method = safe;
                let failure = Err(TransportFailure::Transport {
                    stage,
                    bytes_written: written,
                    message: String::new(),
                });
                let m = mock(vec![failure, response(200, r#"{"value":"a"}"#)]);
                let result = decide(req, &m, &SystemClock, &CancellationToken::new()).await;
                let retry = stage == DispatchStage::BeforeSend && !written && safe;
                assert_eq!(m.calls.load(Ordering::SeqCst), if retry { 2 } else { 1 });
                assert_eq!(result.is_ok(), retry);
                if written {
                    assert!(matches!(
                        result,
                        Err(AgentError::Transport {
                            unknown_outcome: true,
                            code: -32030,
                            ..
                        })
                    ));
                }
            }
        }
    }
    let m = mock(vec![]);
    let mut unsupported = decision();
    unsupported.protocol_version = "2.0".into();
    assert!(matches!(
        decide(unsupported, &m, &SystemClock, &CancellationToken::new()).await,
        Err(AgentError::InvalidParams(_))
    ));
    for kind in [
        DecisionKind::Choice { options: vec![] },
        DecisionKind::Choice {
            options: vec!["same".into(), "same".into()],
        },
        DecisionKind::Score {
            min: f64::NAN,
            max: 1.0,
        },
        DecisionKind::Score { min: 2.0, max: 1.0 },
    ] {
        let mut req = decision();
        req.kind = kind;
        assert!(matches!(
            decide(req, &m, &SystemClock, &CancellationToken::new()).await,
            Err(AgentError::InvalidParams(_))
        ));
    }
    assert_eq!(m.calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn models_real_http_rejects_over_64_mib_and_redirect() {
    use noko_ai_agents::driver::httpturn::HttpxTransport;
    use wiremock::{
        Mock as WireMock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    struct Inspect {
        inner: HttpxTransport,
        cap: AtomicUsize,
        redirect: AtomicUsize,
    }
    impl StreamingHttpTransport for Inspect {
        fn send_buffered<'a>(
            &'a self,
            req: HttpRequest,
            limit: u64,
            cancel: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
            Box::pin(async move {
                let result = self.inner.send_buffered(req, limit, cancel).await;
                if matches!(
                    result,
                    Err(TransportFailure::BodyTooLarge { limit: 67_108_864 })
                ) {
                    self.cap.fetch_add(1, Ordering::SeqCst);
                }
                if matches!(
                    result,
                    Err(TransportFailure::RedirectRefused { status: 302 })
                ) {
                    self.redirect.fetch_add(1, Ordering::SeqCst);
                }
                result
            })
        }
        fn send_streaming<'a>(
            &'a self,
            req: HttpRequest,
            cancel: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
            self.inner.send_streaming(req, cancel)
        }
    }
    let inspect = Inspect {
        inner: HttpxTransport::new(),
        cap: AtomicUsize::new(0),
        redirect: AtomicUsize::new(0),
    };
    let server = MockServer::start().await;
    WireMock::given(method("GET"))
        .and(path("/large/models"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(vec![b'x'; 67_108_865]))
        .mount(&server)
        .await;
    WireMock::given(method("GET"))
        .and(path("/redirect/models"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/large/models"))
        .mount(&server)
        .await;
    let mut req = ListModelsRequest {
        vendor: Vendor::OpenAi,
        protocol_version: "1.0".into(),
        base_url: Some(format!("{}/large", server.uri())),
        api_key_env: None,
        pricing_mode: PricingMode::Off,
        env: EnvMap::default(),
    };
    assert!(
        list_models(
            req.clone(),
            &inspect,
            &SystemClock,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    req.base_url = Some(format!("{}/redirect", server.uri()));
    assert!(
        list_models(req, &inspect, &SystemClock, &CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(inspect.cap.load(Ordering::SeqCst), 1);
    assert_eq!(inspect.redirect.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn decisions_reject_each_invalid_response_kind() {
    use noko_ai_agents::core::AgentError;
    for (kind, body) in [
        (
            DecisionKind::Choice {
                options: vec!["a".into()],
            },
            r#"{"value":"b"}"#,
        ),
        (
            DecisionKind::Score {
                min: 0.0,
                max: 10.0,
            },
            r#"{"value":11}"#,
        ),
        (DecisionKind::Noul, r#"{"value":1.1}"#),
        (DecisionKind::Noul, r#"{"value":true}"#),
        (DecisionKind::Noul, r#"{}"#),
        (DecisionKind::Noul, "not JSON"),
    ] {
        let mut req = decision();
        req.kind = kind;
        let m = mock(vec![response(200, body)]);
        assert!(matches!(
            decide(req, &m, &SystemClock, &CancellationToken::new()).await,
            Err(AgentError::Protocol { code: -32031, .. })
        ));
    }
}
#[tokio::test]
async fn pricing_uses_fallback_table() {
    let req = ListModelsRequest {
        vendor: Vendor::Anthropic,
        protocol_version: "1.0".into(),
        base_url: None,
        api_key_env: None,
        pricing_mode: PricingMode::Offline,
        env: EnvMap::default(),
    };
    let m = mock(vec![response(
        200,
        r#"{"data":[{"id":"claude-3-5-sonnet-20241022"}]}"#,
    )]);
    let models = list_models(req, &m, &SystemClock, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(models[0].pricing.as_ref().unwrap().source, "fallback");
    assert_eq!(
        models[0].pricing.as_ref().unwrap().input_per_million_usd,
        3.0
    );
    assert_eq!(m.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn transcription_all_validation_steps_precede_transport() {
    use noko_ai_agents::utilities::transcription::{TranscriptionRequest, transcribe};
    let dir = tempfile::tempdir().unwrap();
    let missing = dir.path().join("missing.wav");
    let mut req = TranscriptionRequest {
        vendor: Vendor::Codex,
        protocol_version: "bad".into(),
        timeout: std::time::Duration::ZERO,
        audio_path: missing,
        mime_type: "bad".into(),
        model: None,
        base_url: None,
        api_key_env: None,
        env: EnvMap::default(),
    };
    let mock = mock(vec![]);
    let cancel = CancellationToken::new();
    let err = transcribe(req.clone(), &mock, &SystemClock, &cancel)
        .await
        .unwrap_err();
    assert_eq!(err.code, -32021);
    req.vendor = Vendor::OpenAi;
    let err = transcribe(req.clone(), &mock, &SystemClock, &cancel)
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("protocol"));
    req.protocol_version = "1.0".into();
    let err = transcribe(req.clone(), &mock, &SystemClock, &cancel)
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("timeout"));
    req.timeout = std::time::Duration::from_secs(1);
    let err = transcribe(req.clone(), &mock, &SystemClock, &cancel)
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("credential"));
    req.env.insert("OPENAI_API_KEY".into(), "secret".into());
    cancel.cancel();
    let err = transcribe(req.clone(), &mock, &SystemClock, &cancel)
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("cancelled"));
    let err = transcribe(req.clone(), &mock, &SystemClock, &CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("file"));
    let file = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
    req.audio_path = file.path().into();
    let err = transcribe(req, &mock, &SystemClock, &CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(err.code, -32602);
    assert!(err.excerpt.contains("MIME"));
    assert_eq!(mock.calls.load(Ordering::SeqCst), 0);
}

#[test]
fn transcription_classification_precedence_matrix() {
    use TranscriptionFailureKind as K;
    let cases = [
        (true, true, true, 401, K::Transport),
        (false, true, true, 401, K::QuotaExhausted),
        (false, false, true, 401, K::RateLimited),
        (false, false, false, 401, K::AuthFailed),
        (false, false, false, 403, K::AuthFailed),
        (false, false, false, 429, K::RateLimited),
        (false, false, false, 500, K::ServerError),
        (false, false, false, 599, K::ServerError),
        (false, false, false, 400, K::InvalidRequest),
        (false, false, false, 499, K::InvalidRequest),
        (false, false, false, 200, K::Unknown),
        (false, false, false, 600, K::Unknown),
    ];
    for (transport, quota, rate, status, expected) in cases {
        assert_eq!(
            classify_transcription_failure(transport, quota, rate, status),
            expected
        );
    }
}

#[tokio::test]
async fn model_requests_use_vendor_authentication_and_ignore_blank_keys() {
    struct Capture(Mutex<Option<HttpRequest>>);
    impl StreamingHttpTransport for Capture {
        fn send_buffered<'a>(
            &'a self,
            req: HttpRequest,
            _: u64,
            _: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
            Box::pin(async move {
                *self.0.lock().unwrap() = Some(req);
                response(200, r#"{"data":[]}"#)
            })
        }
        fn send_streaming<'a>(
            &'a self,
            _: HttpRequest,
            _: &'a CancellationToken,
        ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
            Box::pin(async { unreachable!() })
        }
    }
    for (vendor, url, header, value) in [
        (
            Vendor::OpenAi,
            "https://api.openai.com/v1/models",
            "authorization",
            "Bearer test-key",
        ),
        (
            Vendor::OpenRouter,
            "https://openrouter.ai/api/v1/models",
            "authorization",
            "Bearer test-key",
        ),
        (
            Vendor::Anthropic,
            "https://api.anthropic.com/v1/models",
            "x-api-key",
            "test-key",
        ),
        (
            Vendor::Gemini,
            "https://generativelanguage.googleapis.com/v1beta/models",
            "x-goog-api-key",
            "test-key",
        ),
        (
            Vendor::CursorApi,
            "https://api.cursor.com/v0/models",
            "authorization",
            "Basic dGVzdC1rZXk6",
        ),
    ] {
        for key in ["test-key", "   "] {
            let mut env = EnvMap::default();
            env.insert("TEST_KEY".into(), key.into());
            let req = ListModelsRequest {
                vendor,
                protocol_version: "1.0".into(),
                base_url: None,
                api_key_env: Some("TEST_KEY".into()),
                pricing_mode: PricingMode::Off,
                env,
            };
            let capture = Capture(Mutex::new(None));
            list_models(req, &capture, &SystemClock, &CancellationToken::new())
                .await
                .unwrap();
            let request = capture.0.lock().unwrap().take().unwrap();
            assert_eq!(request.url, url);
            if key.trim().is_empty() {
                assert!(!request.headers.contains_key(header));
            } else {
                assert_eq!(request.headers[header], value);
            }
            if vendor == Vendor::Anthropic {
                assert_eq!(request.headers["anthropic-version"], "2023-06-01");
            }
            if vendor == Vendor::Gemini || vendor == Vendor::Anthropic {
                assert!(!request.headers.contains_key("authorization"));
            }
        }
    }
}

#[tokio::test]
async fn transcription_extracts_provider_error_signals_and_retry_after() {
    use noko_ai_agents::utilities::transcription::{TranscriptionRequest, transcribe};
    let file = tempfile::NamedTempFile::new().unwrap();
    for (vendor, status, body, expected, retry) in [
        (
            Vendor::Gemini,
            429,
            r#"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You exceeded your current quota"}}"#,
            TranscriptionFailureKind::QuotaExhausted,
            None,
        ),
        (
            Vendor::Gemini,
            400,
            r#"{"error":{"details":[{"reason":"RATE_LIMIT_EXCEEDED"}]}}"#,
            TranscriptionFailureKind::RateLimited,
            None,
        ),
        (
            Vendor::OpenAi,
            429,
            r#"{"error":{"type":"insufficient_quota","code":null}}"#,
            TranscriptionFailureKind::QuotaExhausted,
            None,
        ),
        (
            Vendor::OpenRouter,
            429,
            r#"{"error":{"code":"QUOTA_EXCEEDED"}}"#,
            TranscriptionFailureKind::QuotaExhausted,
            Some(42),
        ),
    ] {
        let mut env = EnvMap::default();
        env.insert("TEST_KEY".into(), "secret".into());
        let req = TranscriptionRequest {
            vendor,
            protocol_version: "1.0".into(),
            timeout: std::time::Duration::from_secs(1),
            audio_path: file.path().into(),
            mime_type: "audio/wav".into(),
            model: None,
            base_url: None,
            api_key_env: Some("TEST_KEY".into()),
            env,
        };
        let mut reply = response(status, body).unwrap();
        if retry.is_some() {
            reply
                .headers
                .insert(http::header::RETRY_AFTER, "42".parse().unwrap());
        }
        let mock = mock(vec![Ok(reply)]);
        let error = transcribe(req, &mock, &SystemClock, &CancellationToken::new())
            .await
            .unwrap_err();
        assert_eq!(error.kind, expected);
        assert_eq!(error.status, Some(status));
        assert_eq!(error.retry_after_secs, retry);
        assert_eq!(mock.calls.load(Ordering::SeqCst), 1);
    }
}
