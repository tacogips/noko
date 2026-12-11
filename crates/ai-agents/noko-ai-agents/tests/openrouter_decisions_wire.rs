//! Synthetic OpenRouter Decisions fixtures and loopback wire tests.
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::HttpxTransport,
    utilities::openrouter_decisions::{self, Answer, ClientConfig, DecisionsRequest},
};
use noko_clock::SystemClock;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

fn request(kind: &str) -> DecisionsRequest {
    let (model, question) = match kind {
        "choice" => (
            "perplexity/pplx-decider-v1.3",
            json!({"type":"choice","criteria":{"yes":"Yes","no":"No"}}),
        ),
        "score" => (
            "perplexity/pplx-decider-v1.3",
            json!({"type":"score","criteria":["low","high"]}),
        ),
        "box_jev" => (
            "typesafe/jev-1.14",
            json!({"type":"box","instructions":"Locate"}),
        ),
        _ => (
            "perplexity/pplx-decider-v1.3",
            json!({"type":"noul","instructions":"classify"}),
        ),
    };
    serde_json::from_value(json!({"model":model,"state":"context","questions":{"answer":question}}))
        .unwrap()
}
fn fixture(name: &str) -> Vec<u8> {
    let path = format!(
        "{}/../../../testdata/openrouter-decisions/seed/{name}.json",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::read(path).unwrap()
}

#[test]
fn contract_seed_answers_decode_and_refusal_fails_closed() {
    let decode =
        |name| openrouter_decisions::decode_response(&fixture(name), &request(name)).unwrap();
    let noul = decode("noul");
    assert_eq!(noul.usage.input_tokens, 10);
    assert!(matches!(
        noul.answers.get("answer"),
        Some(Answer::Noul {
            noul: 0.75,
            confidence: Some(0.8)
        })
    ));
    assert!(matches!(
        decode("noul_no_confidence").answers.get("answer"),
        Some(Answer::Noul {
            noul: 0.9896,
            confidence: None
        })
    ));
    let choice = decode("choice");
    match &choice.answers["answer"] {
        Answer::Choice {
            choice,
            probabilities: Some(probabilities),
            confidence,
        } => {
            assert_eq!(choice, "yes");
            assert_eq!(
                probabilities,
                &[("no".into(), 0.3), ("yes".into(), 0.7)].into()
            );
            assert_eq!(*confidence, None);
        }
        answer => panic!("unexpected choice answer: {answer:?}"),
    }
    let score = decode("score");
    match &score.answers["answer"] {
        Answer::Score {
            score,
            probabilities: Some(probabilities),
            legend: Some(legend),
            confidence,
        } => {
            assert_eq!(*score, 0.7);
            assert_eq!(
                probabilities,
                &[("0".into(), 0.3), ("1".into(), 0.7)].into()
            );
            assert_eq!(
                legend,
                &[("0".into(), json!("low")), ("1".into(), json!("high"))].into()
            );
            assert_eq!(*confidence, None);
        }
        answer => panic!("unexpected score answer: {answer:?}"),
    }
    let box_result = decode("box_jev");
    match &box_result.answers["answer"] {
        Answer::Box { bounds, confidence } => {
            assert_eq!(
                (bounds.top, bounds.bottom, bounds.left, bounds.right),
                (0.1, 0.9, 0.2, 0.8)
            );
            assert_eq!(*confidence, None);
        }
        answer => panic!("unexpected box answer: {answer:?}"),
    }
    match openrouter_decisions::decode_response(&fixture("refusal"), &request("noul")) {
        Err(openrouter_decisions::DecisionsError::Refused { keys }) => {
            assert_eq!(keys, vec!["answer"])
        }
        result => panic!("unexpected refusal result: {result:?}"),
    }
    assert!(matches!(
        openrouter_decisions::decode_response(&fixture("box_jev"), &{
            let mut req = request("noul");
            req.model = "typesafe/jev-1.14".into();
            req
        }),
        Err(openrouter_decisions::DecisionsError::Protocol(_))
    ));
}

#[test]
fn slug_and_numeric_boundaries_are_enforced() {
    let mut alias_req = request("noul");
    alias_req.model = "~perplexity/pplx-decider-flash-latest".into();
    for slug in [
        "perplexity/pplx-decider-flash-v1.3",
        "perplexity/pplx-decider-flash-v1.3-20261203",
    ] {
        let mut alias_body: Value = serde_json::from_slice(&fixture("noul")).unwrap();
        alias_body["model"] = json!(slug);
        let result = openrouter_decisions::decode_response(
            &serde_json::to_vec(&alias_body).unwrap(),
            &alias_req,
        )
        .unwrap();
        assert_eq!(result.resolved_model_family, slug);
    }
    let mut free_req = request("noul");
    free_req.model = "perplexity/pplx-decider-v1.3:free".into();
    let mut free_body: Value = serde_json::from_slice(&fixture("noul_no_confidence")).unwrap();
    free_body["model"] = json!("perplexity/pplx-decider-v1.3-20261112");
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&free_body).unwrap(), &free_req)
            .is_ok()
    );
    free_body["model"] = json!("other/pplx-decider-v1.3-20261112");
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&free_body).unwrap(), &free_req)
            .is_err()
    );
    let req = request("choice");
    let mut body: Value = serde_json::from_slice(&fixture("choice")).unwrap();
    body["model"] = json!("perplexity/pplx-decider-v1.3-20261203");
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&body).unwrap(), &req).is_ok()
    );
    body["model"] = json!("other/pplx-decider-v1.3-20261203");
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&body).unwrap(), &req).is_err()
    );
    body["model"] = json!("perplexity/pplx-decider-v1.3");
    body["answers"]["answer"]["probabilities"] = json!({"yes":0.7,"no":0.31});
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&body).unwrap(), &req).is_ok()
    );
    body["answers"]["answer"]["probabilities"] = json!({"yes":0.7,"no":0.312});
    assert!(
        openrouter_decisions::decode_response(&serde_json::to_vec(&body).unwrap(), &req).is_err()
    );
    let mut score: Value = serde_json::from_slice(&fixture("score")).unwrap();
    score["answers"]["answer"]["score"] = json!(1.000001);
    assert!(
        openrouter_decisions::decode_response(
            &serde_json::to_vec(&score).unwrap(),
            &request("score")
        )
        .is_err()
    );
}

#[tokio::test]
async fn posts_authorization_and_body_session_to_decisions_endpoint() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/api/alpha/decisions"))
        .and(header("authorization", "Bearer synthetic-credential"))
        .and(header("content-type", "application/json"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(fixture("noul")))
        .expect(1)
        .mount(&server)
        .await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    let mut req = request("noul");
    req.session_id = Some("test-session".into());
    let result = openrouter_decisions::evaluate(
        req,
        &config,
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(result.answers.len(), 1);
    let received = server.received_requests().await.unwrap();
    assert!(!received[0].headers.contains_key("x-session-id"));
    let sent: Value = serde_json::from_slice(&received[0].body).unwrap();
    assert_eq!(sent["session_id"], "test-session");
}

#[test]
fn error_seed_fixtures_decode_as_error_envelopes() {
    for (name, code) in [("error_400", 400), ("error_402", 402), ("error_429", 429)] {
        let error = openrouter_decisions::parse_error_envelope(&fixture(name), "").unwrap();
        assert_eq!(error.code, code);
    }
}

fn replay_extraction(body: &[u8]) {
    let value: Value = serde_json::from_slice(body).unwrap();
    let request: openrouter_decisions::ExtractionRequest = serde_json::from_value(json!({
        "model": value["model"], "state": "a東京😀!abcdef",
        "fields": {"place": {"type": "text"}, "items": {"type": "list", "items": "text"}}
    }))
    .unwrap();
    openrouter_decisions::decode_extraction_response(body, &request).unwrap();
}

#[test]
fn extraction_fixture_replay_uses_extraction_decoder() {
    replay_extraction(&fixture("extraction"));
}

#[test]
fn manifest_routed_seed_fixtures_replay() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/openrouter-decisions");
    let manifest = std::fs::read_to_string(root.join("MANIFEST.toml")).unwrap();
    let mut count = 0;
    for block in manifest.split("[[fixtures]]") {
        if !block
            .lines()
            .any(|line| line.trim() == "route = \"extractions\"")
        {
            continue;
        }
        let path = block
            .lines()
            .find_map(|line| line.trim().strip_prefix("path = \""))
            .and_then(|value| value.strip_suffix('"'))
            .unwrap();
        if !path.starts_with("seed/") {
            continue;
        }
        count += 1;
        let body = std::fs::read(root.join(path)).unwrap();
        let value: Value = serde_json::from_slice(&body).unwrap();
        if value.get("error").is_some() {
            assert!(openrouter_decisions::parse_error_envelope(&body, "").is_some());
        } else if value["answers"].get("invoice_number").is_some() {
            let state = format!("Invoice INV-2041{}Alice, Bob", " ".repeat(27));
            let req: openrouter_decisions::ExtractionRequest = serde_json::from_value(json!({
                "model": value["model"], "state":state,
                "fields":{"invoice_number":{"type":"text"}, "contacts":{"type":"list","items":"text"}}
            })).unwrap();
            openrouter_decisions::decode_extraction_response(&body, &req).unwrap();
        } else {
            replay_extraction(&body);
        }
    }
    assert!(count > 0, "no manifest-routed seed fixtures");
}

#[test]
fn recorded_fixtures_replay_when_present() {
    let directory = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/openrouter-decisions/recorded");
    if !directory.exists() {
        return;
    }
    let manifest =
        std::fs::read_to_string(directory.parent().unwrap().join("MANIFEST.toml")).unwrap();
    for entry in std::fs::read_dir(directory).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|x| x.to_str()) != Some("json") {
            continue;
        }
        let body = std::fs::read(&path).unwrap();
        let value: Value = serde_json::from_slice(&body).unwrap();
        if value.get("error").is_some() {
            assert!(
                openrouter_decisions::parse_error_envelope(&body, "").is_some(),
                "{}",
                path.display()
            );
            continue;
        }
        let relative = format!("recorded/{}", path.file_name().unwrap().to_str().unwrap());
        let metadata = manifest
            .split("[[fixtures]]")
            .find(|block| {
                block
                    .lines()
                    .any(|line| line.trim() == format!("path = \"{relative}\""))
            })
            .unwrap_or_else(|| panic!("missing fixture metadata: {relative}"));
        if metadata.lines().any(|line| {
            matches!(
                line.trim(),
                "question_kind = \"extraction\"" | "route = \"extractions\""
            )
        }) {
            replay_extraction(&body);
            continue;
        }
        let mut questions = serde_json::Map::new();
        for (key, answer) in value["answers"].as_object().unwrap() {
            let question = match answer["type"].as_str().unwrap() {
                "choice" => {
                    let mut options = serde_json::Map::new();
                    if let Some(probabilities) = answer["probabilities"].as_object() {
                        for key in probabilities.keys() {
                            options.insert(key.clone(), json!("option"));
                        }
                    }
                    options.insert(
                        answer["choice"].as_str().unwrap().to_owned(),
                        json!("option"),
                    );
                    if options.len() < 2 {
                        options.insert("other".into(), json!("option"));
                    }
                    json!({"type":"choice","criteria":options})
                }
                "score" => {
                    let mut count = answer["score"].as_f64().unwrap().ceil() as usize + 1;
                    for field in ["probabilities", "legend"] {
                        if let Some(map) = answer[field].as_object() {
                            for key in map.keys() {
                                count = count.max(key.parse::<usize>().unwrap() + 1);
                            }
                        }
                    }
                    json!({"type":"score","criteria":vec!["level"; count]})
                }
                "box" => json!({"type":"box","instructions":"locate"}),
                _ => json!({"type":"noul","instructions":"classify"}),
            };
            questions.insert(key.clone(), question);
        }
        let req: DecisionsRequest = serde_json::from_value(
            json!({"model":value["model"],"state":"context","questions":questions}),
        )
        .unwrap();
        let result = openrouter_decisions::decode_response(&body, &req);
        let has_refusal = value["answers"]
            .as_object()
            .unwrap()
            .values()
            .any(|a| a["type"] == "refusal");
        if has_refusal {
            assert!(
                matches!(
                    result,
                    Err(openrouter_decisions::DecisionsError::Refused { .. })
                ),
                "{}",
                path.display()
            );
        } else {
            assert_eq!(
                result.unwrap().answers.len(),
                questions_len(&value),
                "{}",
                path.display()
            );
        }
    }
}
fn questions_len(value: &Value) -> usize {
    value["answers"].as_object().unwrap().len()
}

#[test]
fn protocol_rejects_invalid_answers_and_citations() {
    let original: Value = serde_json::from_slice(&fixture("choice")).unwrap();
    let mutations = [
        json!({"type":"choice","choice":"missing"}),
        json!({"type":"noul","noul":0.4}),
        json!({"type":"choice","choice":"yes","confidence":1.1}),
        json!({"type":"choice","choice":"yes","probabilities":{"unknown":1.0}}),
    ];
    for answer in mutations {
        let mut body = original.clone();
        body["answers"]["answer"] = answer;
        assert!(
            openrouter_decisions::decode_response(
                &serde_json::to_vec(&body).unwrap(),
                &request("choice")
            )
            .is_err()
        );
    }
    let mut body = original.clone();
    let moved = body["answers"]["answer"].take();
    body["answers"].as_object_mut().unwrap().remove("answer");
    body["answers"]["other"] = moved;
    assert!(
        openrouter_decisions::decode_response(
            &serde_json::to_vec(&body).unwrap(),
            &request("choice")
        )
        .is_err()
    );
    let mut body = original;
    body["annotations"] = json!([{"type":"url_citation","url_citation":{"url":"not a URL"}}]);
    assert!(
        openrouter_decisions::decode_response(
            &serde_json::to_vec(&body).unwrap(),
            &request("choice")
        )
        .is_err()
    );
}
