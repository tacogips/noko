//! Synthetic extraction wire and span tests.
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::HttpxTransport,
    utilities::openrouter_decisions::{
        self as api, ClientConfig, DecisionsError, ExtractionRequest,
    },
};
use noko_clock::SystemClock;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

fn request() -> ExtractionRequest {
    serde_json::from_value(json!({"model":"perplexity/pplx-decider-v1.3","state":"a東京😀!abcdef","fields":{"place":{"type":"text"},"items":{"type":"list","items":"text"}}})).unwrap()
}
fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../../../testdata/openrouter-decisions/seed/{name}.json"
        )),
    )
    .unwrap()
}
async fn run(
    body: Vec<u8>,
    req: ExtractionRequest,
    expected_sends: u64,
) -> Result<api::ExtractionResult, DecisionsError> {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/api/alpha/extractions"))
        .and(header("authorization", "Bearer synthetic-credential"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(body))
        .expect(expected_sends)
        .mount(&server)
        .await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    api::extract(
        req,
        &config,
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await
}
#[tokio::test]
async fn multibyte_fixture_and_recording_replay() {
    assert!(run(fixture("extraction"), request(), 1).await.is_ok());
    let recording = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/openrouter-decisions/recorded/extraction.json");
    let body = std::fs::read(recording).unwrap();
    let result = run(body.clone(), request(), 1).await.unwrap();
    assert!(matches!(
        &result.answers["items"],
        api::ExtractionAnswer::List {
            values: None,
            spans: None
        }
    ));
    assert!(api::validate_spans(&request().state, &result).is_ok());
    let mut null_text: Value = serde_json::from_slice(&body).unwrap();
    null_text["answers"]["place"] = json!({"type":"text","value":null});
    let result = run(serde_json::to_vec(&null_text).unwrap(), request(), 1)
        .await
        .unwrap();
    assert!(matches!(
        &result.answers["place"],
        api::ExtractionAnswer::Text {
            value: None,
            span: None
        }
    ));
    assert!(api::validate_spans(&request().state, &result).is_ok());
}
#[tokio::test]
async fn invalid_spans_and_answers_fail_closed() {
    assert!(
        run(fixture("extraction_bad_span"), request(), 1)
            .await
            .is_err()
    );
    let base: Value = serde_json::from_slice(&fixture("extraction")).unwrap();
    for (key, value) in [
        ("span", json!([1, 7])), // UTF-8 byte offsets for 東京
        ("value", json!("大阪")),
    ] {
        let mut body = base.clone();
        body["answers"]["place"][key] = value;
        assert!(
            run(serde_json::to_vec(&body).unwrap(), request(), 1)
                .await
                .is_err()
        );
    }
    let mut body = base.clone();
    body["answers"]["items"]["spans"] = json!([[3, 4]]);
    assert!(
        run(serde_json::to_vec(&body).unwrap(), request(), 1)
            .await
            .is_err()
    );
    let mut missing = base.clone();
    missing["answers"].as_object_mut().unwrap().remove("place");
    assert!(matches!(
        run(serde_json::to_vec(&missing).unwrap(), request(), 1).await,
        Err(DecisionsError::Protocol(api::AnswerViolation::Keys))
    ));
    let mut extra = base.clone();
    extra["answers"]["extra"] = json!({"type":"text","value":"a","span":[0,1]});
    assert!(matches!(
        run(serde_json::to_vec(&extra).unwrap(), request(), 1).await,
        Err(DecisionsError::Protocol(api::AnswerViolation::Keys))
    ));
    let mut wrong_type = base.clone();
    wrong_type["answers"]["place"] = json!({"type":"list","values":[],"spans":[]});
    assert!(matches!(
        run(serde_json::to_vec(&wrong_type).unwrap(), request(), 1).await,
        Err(DecisionsError::Protocol(
            api::AnswerViolation::InvalidAnswer
        ))
    ));
    let mut body = base;
    body["answers"]["place"] = json!({"type":"refusal"});
    assert!(matches!(
        run(serde_json::to_vec(&body).unwrap(), request(), 1).await,
        Err(DecisionsError::Refused { .. })
    ));
}
#[tokio::test]
async fn too_many_fields_rejected_before_send() {
    let mut req = request();
    let field = req.fields["place"].clone();
    for n in 0..129 {
        req.fields.insert(format!("f{n}"), field.clone());
    }
    assert!(matches!(
        run(fixture("extraction"), req, 0).await,
        Err(DecisionsError::InvalidRequest(_))
    ));
}
#[test]
fn rejects_non_text_state_and_unknown_fields() {
    let mut value = serde_json::to_value(request()).unwrap();
    value["state"] = json!({"text":"abc"});
    assert!(serde_json::from_value::<ExtractionRequest>(value).is_err());
    let mut value = serde_json::to_value(request()).unwrap();
    value["unknown"] = json!(true);
    assert!(serde_json::from_value::<ExtractionRequest>(value).is_err());
}

#[test]
fn list_item_wire_enum_and_model_restrictions() {
    let mut value = serde_json::to_value(request()).unwrap();
    assert_eq!(value["fields"]["items"]["items"], "text");
    for item in ["text", "number", "date"] {
        value["fields"]["items"]["items"] = json!(item);
        let req: ExtractionRequest = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(api::validate_extraction(&req).is_ok(), item == "text");
        value["model"] = json!("other/model");
        let req: ExtractionRequest = serde_json::from_value(value.clone()).unwrap();
        assert!(api::validate_extraction(&req).is_ok());
        value["model"] = json!("perplexity/pplx-decider-v1.3");
    }
    value["fields"]["items"]["items"] = json!({"type":"text"});
    assert!(serde_json::from_value::<ExtractionRequest>(value).is_err());
}

#[tokio::test]
async fn embedded_instructions_are_sent_with_sorted_keys() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(fixture("extraction")))
        .mount(&server)
        .await;
    let mut config = ClientConfig::new(SecretString::new("synthetic-credential"));
    config.base_url = format!("{}/api", server.uri());
    config.allow_loopback_http = true;
    let mut req = request();
    for field in req.fields.values_mut() {
        let (api::Field::Text { instructions } | api::Field::List { instructions, .. }) = field;
        *instructions = Some(json!({"z": 1, "a": [{"y": 2, "b": 3}]}));
    }
    // Only the sent bytes matter here, not how the response decodes.
    let _ = api::extract(
        req,
        &config,
        &HttpxTransport::new(),
        &SystemClock,
        &CancellationToken::new(),
    )
    .await;
    let sent = server.received_requests().await.unwrap();
    assert_eq!(
        std::str::from_utf8(&sent[0].body).unwrap(),
        r#"{"model":"perplexity/pplx-decider-v1.3","state":"a東京😀!abcdef","fields":{"items":{"type":"list","items":"text","instructions":{"a":[{"b":3,"y":2}],"z":1}},"place":{"type":"text","instructions":{"a":[{"b":3,"y":2}],"z":1}}}}"#
    );
}
