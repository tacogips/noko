//! Synthetic loopback coverage for the TypeSafe adapter.
use noko_ai_agents::{
    core::AgentError,
    driver::httpturn::HttpxTransport,
    utilities::typesafe::{self, Answer, ImageAsset, Question, Request},
};
use serde_json::json;
use std::{collections::BTreeMap, time::Duration};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

fn request(server: &MockServer) -> Request {
    Request {
        model: "jev-latest".into(),
        state: json!({"photo":"fixture-image", "text":"fixture"}),
        questions: BTreeMap::from([
            (
                "choice".into(),
                Question::Choice {
                    instructions: json!("Choose"),
                    criteria: BTreeMap::from([("a".into(), json!("A")), ("b".into(), json!("B"))]),
                },
            ),
            (
                "score".into(),
                Question::Score {
                    instructions: json!("Rate"),
                    criteria: vec![json!("low"), json!("high")],
                },
            ),
            (
                "noul".into(),
                Question::Noul {
                    instructions: json!("Yes?"),
                    criteria: None,
                },
            ),
            (
                "box".into(),
                Question::Box {
                    instructions: json!("Find fixture-image"),
                },
            ),
        ]),
        assets: BTreeMap::from([(
            "fixture-image".into(),
            ImageAsset {
                format: "png".into(),
                bytes: vec![1, 2, 3],
            },
        )]),
        env: BTreeMap::from([("TYPESAFE_API_KEY".into(), "synthetic-secret".into())])
            .into_iter()
            .collect(),
        api_key_env: None,
        base_url: Some(format!("{}/v1", server.uri())),
    }
}
fn response() -> serde_json::Value {
    json!({"model":"jev-test", "answers":{
        "choice":{"type":"choice","choice":"a","confidence":0.6,"probabilities":{"a":0.7,"b":0.3}},
        "score":{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","1":"high"},"probabilities":{"0":0.6,"1":0.4}},
        "noul":{"type":"noul","noul":0.8},
        "box":{"type":"box","box":{"top":0.1,"bottom":0.8,"left":0.2,"right":0.9},"confidence":0.9}
    },"usage":{"input_tokens":10,"output_tokens":5}})
}
async fn run(req: Request) -> Result<typesafe::ResultSet, AgentError> {
    typesafe::evaluate(req, &HttpxTransport::new(), &CancellationToken::new()).await
}
#[tokio::test]
async fn mixed_primitives_preserve_wire_answers_and_usage() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .and(header("authorization", "Bearer synthetic-secret"))
        .and(header("typesafe-danger-zone-images", "true"))
        .respond_with(ResponseTemplate::new(200).set_body_json(response()))
        .expect(1)
        .mount(&server)
        .await;
    let result = run(request(&server)).await.unwrap();
    assert_eq!(result.usage.unwrap().input_tokens, 10);
    match &result.answers["choice"] {
        Answer::Choice { probabilities, .. } => assert_eq!(probabilities["b"], 0.3),
        _ => panic!("wrong answer"),
    }
    match &result.answers["score"] {
        Answer::Score { probabilities, .. } => assert_eq!(probabilities["1"], 0.4),
        _ => panic!("wrong answer"),
    }
    assert!(matches!(result.answers["noul"], Answer::Noul { .. }));
    assert!(matches!(result.answers["box"], Answer::Box { .. }));
    let requests = server.received_requests().await.unwrap();
    let body: serde_json::Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(body["assets"]["fixture-image"]["data_base64"], "AQID");
    assert_eq!(body["questions"]["choice"]["criteria"]["a"], "A");
}
#[tokio::test]
async fn status_and_protocol_errors_are_sanitized_and_not_retried() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(401).set_body_string("synthetic-secret provider text"))
        .expect(1)
        .mount(&server)
        .await;
    let error = run(request(&server)).await.unwrap_err().to_string();
    assert!(error.contains("401"));
    assert!(!error.contains("synthetic-secret") && !error.contains("provider text"));
    let server = MockServer::start().await;
    let mut bad = response();
    bad["answers"]["noul"] = json!({"type":"score","score":0.5});
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(bad))
        .expect(1)
        .mount(&server)
        .await;
    assert!(matches!(
        run(request(&server)).await,
        Err(AgentError::Protocol { .. })
    ));
    let server = MockServer::start().await;
    let mut bad = response();
    bad["answers"].as_object_mut().unwrap().remove("noul");
    bad["answers"]["other"] = json!({"type":"noul","noul":0.8});
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(bad))
        .expect(1)
        .mount(&server)
        .await;
    assert!(matches!(
        run(request(&server)).await,
        Err(AgentError::Protocol { .. })
    ));
}
#[tokio::test]
async fn provider_redirects_do_not_forward_credentials() {
    let server = MockServer::start().await;
    let destination = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .and(header("authorization", "Bearer synthetic-secret"))
        .respond_with(
            ResponseTemplate::new(307)
                .insert_header("location", format!("{}/unexpected", destination.uri())),
        )
        .expect(1)
        .mount(&server)
        .await;

    let error = run(request(&server)).await.unwrap_err();
    assert!(matches!(error, AgentError::Transport { .. }));
    assert!(!error.to_string().contains("synthetic-secret"));
    assert!(destination.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn cancellation_interrupts_inflight_request() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_delay(Duration::from_secs(5))
                .set_body_json(response()),
        )
        .mount(&server)
        .await;
    let token = CancellationToken::new();
    let transport = HttpxTransport::new();
    let future = typesafe::evaluate(request(&server), &transport, &token);
    tokio::pin!(future);
    tokio::select! { _ = tokio::time::sleep(Duration::from_millis(100)) => token.cancel(), result = &mut future => panic!("completed early: {result:?}") }
    assert!(matches!(future.await, Err(AgentError::Cancelled)));
}
#[tokio::test]
async fn rejects_invalid_values_and_oversized_request() {
    let server = MockServer::start().await;
    let mut bad = response();
    bad["answers"]["box"]["box"]["left"] = json!(0.95);
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(bad))
        .expect(1)
        .mount(&server)
        .await;
    assert!(matches!(
        run(request(&server)).await,
        Err(AgentError::Protocol { .. })
    ));
    let mut req = request(&server);
    req.state = json!("x".repeat(32 * 1024 * 1024));
    assert!(matches!(run(req).await, Err(AgentError::InvalidParams(_))));
}

#[tokio::test]
async fn duplicate_ids_and_oversized_responses_are_rejected() {
    let server = MockServer::start().await;
    let mut req = request(&server);
    req.questions.retain(|id, _| id == "noul");
    req.assets.clear();
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_string(
            r#"{"model":"jev-test","answers":{"noul":{"type":"noul","noul":0.1},"noul":{"type":"noul","noul":0.9}}}"#,
        ))
        .expect(1).mount(&server).await;
    assert!(matches!(run(req).await, Err(AgentError::Protocol { .. })));

    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(vec![b'x'; 8 * 1024 * 1024 + 1]))
        .expect(1)
        .mount(&server)
        .await;
    assert!(run(request(&server)).await.is_err());
}

#[tokio::test]
async fn rejects_duplicate_choice_and_score_response_map_keys() {
    let cases = [
        (
            "choice",
            r#"{"type":"choice","choice":"a","confidence":0.6,"probabilities":{"a":0.7,"a":0.7,"b":0.3}}"#,
        ),
        (
            "score",
            r#"{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","0":"low","1":"high"},"probabilities":{"0":0.6,"1":0.4}}"#,
        ),
        (
            "score",
            r#"{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","1":"high"},"probabilities":{"0":0.6,"0":0.6,"1":0.4}}"#,
        ),
    ];
    for (question, answer) in cases {
        let server = MockServer::start().await;
        let mut req = request(&server);
        req.questions.retain(|id, _| id == question);
        req.assets.clear();
        let body = format!(r#"{{"model":"jev-test","answers":{{"{question}":{answer}}}}}"#);
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        assert!(
            matches!(run(req).await, Err(AgentError::Protocol { .. })),
            "{question}: {answer}"
        );
    }
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_TYPESAFE=1 and a TypeSafe credential"]
async fn live_typesafe_decides_a_synthetic_question() {
    assert_eq!(
        std::env::var("NOKO_TEST_LIVE_TYPESAFE").as_deref(),
        Ok("1"),
        "live TypeSafe test requires explicit opt-in"
    );
    let key = std::env::var("TYPESAFE_API_KEY").expect("TypeSafe credential is required");
    let result = run(Request {
        model: "jev-latest".into(),
        state: json!("The square is green. The circle is blue."),
        questions: BTreeMap::from([(
            "shape".into(),
            Question::Choice {
                instructions: json!("Which shape is blue?"),
                criteria: BTreeMap::from([
                    ("square".into(), json!("The square")),
                    ("circle".into(), json!("The circle")),
                ]),
            },
        )]),
        assets: BTreeMap::new(),
        env: [("TYPESAFE_API_KEY".into(), key)].into_iter().collect(),
        api_key_env: None,
        base_url: None,
    })
    .await
    .expect("TypeSafe evaluation should return a valid typed answer");
    assert!(
        matches!(result.answers.get("shape"), Some(Answer::Choice { choice, .. }) if choice == "circle")
    );
}
