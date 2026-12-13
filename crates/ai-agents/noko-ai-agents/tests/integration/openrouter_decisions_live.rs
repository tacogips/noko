//! Explicitly opted-in OpenRouter Decisions and Extractions smoke test.
use std::{path::PathBuf, sync::Mutex, time::Duration};

use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, header::AUTHORIZATION};
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::{
        BufferedHttpResponse, HttpRequest, HttpxTransport, StreamingHttpResponse,
        StreamingHttpTransport, TransportFailure,
    },
    executor::BoxFuture,
    utilities::openrouter_decisions::{
        self as api, Answer, ClientConfig, DecisionsRequest, ExtractionRequest,
    },
};
use noko_clock::SystemClock;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

const STATE: &str = "東京 is sunny. The temperature is warm.";
const EXTRACTION_STATE: &str = "a東京😀!abcdef";

#[derive(Default)]
struct Recorder {
    inner: HttpxTransport,
    bodies: Mutex<Vec<(u16, Vec<u8>)>>,
}
impl StreamingHttpTransport for Recorder {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let response = self.inner.send_buffered(req, limit, cancel).await?;
            self.bodies
                .lock()
                .expect("recording lock")
                .push((response.status, response.body.clone()));
            Ok(response)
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

fn zero_numbers(value: &mut Value) {
    match value {
        Value::Number(_) => *value = json!(0),
        Value::Array(values) => values.iter_mut().for_each(zero_numbers),
        Value::Object(values) => values.values_mut().for_each(zero_numbers),
        _ => {}
    }
}

fn scrub_account_fields(value: &mut Value) {
    match value {
        Value::Array(values) => values.iter_mut().for_each(scrub_account_fields),
        Value::Object(values) => {
            values.remove("user_id");
            values.remove("openrouter_metadata");
            values.values_mut().for_each(scrub_account_fields);
        }
        _ => {}
    }
}

#[test]
fn scrub_removes_account_fields_from_nested_success_and_error_bodies() {
    for mut body in [
        json!({"user_id":"private", "answers":[{"openrouter_metadata":{"user_id":"private"}}]}),
        json!({"error":{"user_id":"private", "openrouter_metadata": {"secret":"private"}}}),
    ] {
        scrub_account_fields(&mut body);
        let result = serde_json::to_string(&body).unwrap();
        assert!(!result.contains("user_id") && !result.contains("openrouter_metadata"));
        assert!(!result.contains("private"));
    }
}

fn record(body: &[u8], kind: &str, key: &str, total: &mut f64) {
    let mut value: Value = serde_json::from_slice(body).expect("response JSON");
    if value.get("error").is_none() {
        let cost = value
            .pointer("/usage/cost")
            .and_then(Value::as_f64)
            .expect("response must report cost");
        assert!(cost.is_finite() && cost >= 0.0, "invalid response cost");
        *total += cost;
        assert!(*total < 0.50, "live smoke cost budget reached");
    }
    scrub_account_fields(&mut value);
    let object = value.as_object_mut().expect("response object");
    if !object.contains_key("error") {
        object.insert("id".into(), json!(format!("gen-dec-RECORDED-{kind}")));
        let usage = object
            .get_mut("usage")
            .and_then(Value::as_object_mut)
            .expect("usage object");
        usage.insert("cost".into(), json!(0));
        if let Some(details) = usage.get_mut("cost_details") {
            zero_numbers(details);
        }
    }
    let fixture = serde_json::to_vec_pretty(&value).expect("serialize fixture");
    assert!(
        !fixture
            .windows(key.len())
            .any(|window| window == key.as_bytes()),
        "fixture contains credential"
    );
    assert!(
        !fixture.windows(6).any(|window| window == b"sk-or-"),
        "fixture contains credential prefix"
    );
    assert!(!fixture.windows(b"user_id".len()).any(|w| w == b"user_id"));
    assert!(
        !fixture
            .windows(b"openrouter_metadata".len())
            .any(|w| w == b"openrouter_metadata")
    );
    let directory = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/openrouter-decisions/recorded");
    std::fs::create_dir_all(&directory).expect("create fixture directory");
    std::fs::write(directory.join(format!("{kind}.json")), fixture)
        .expect("write sanitized fixture");
    let model = value["model"].as_str().unwrap_or("unknown");
    let manifest_path = directory
        .parent()
        .expect("fixture parent")
        .join("MANIFEST.toml");
    let manifest = std::fs::read_to_string(&manifest_path).expect("read fixture manifest");
    let path = format!("recorded/{kind}.json");
    let path_line = format!(
        "path = {}",
        serde_json::to_string(&path).expect("path encoding")
    );
    let retained: Vec<&str> = manifest
        .split("[[fixtures]]")
        .filter(|block| !block.lines().any(|line| line.trim() == path_line))
        .collect();
    let mut updated = retained.first().copied().unwrap_or_default().to_owned();
    for block in retained.iter().skip(1) {
        updated.push_str("[[fixtures]]");
        updated.push_str(block);
    }
    if !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(&format!("\n[[fixtures]]\n{path_line}\norigin = \"live-recorded\"\nmodel = {}\ndate = \"{}\"\nquestion_kind = \"{kind}\"\n", serde_json::to_string(model).expect("model encoding"), chrono::Utc::now().format("%Y-%m-%d")));
    assert!(
        !updated.contains(key) && !updated.contains("sk-or-"),
        "manifest contains credential"
    );
    std::fs::write(manifest_path, updated).expect("write fixture manifest");
}

async fn key_usage(headers: &HeaderMap, cancel: &CancellationToken) -> f64 {
    let request = HttpRequest {
        method: Method::GET,
        url: "https://openrouter.ai/api/v1/key".into(),
        headers: headers.clone(),
        body: Bytes::new(),
        timeout: Some(Duration::from_secs(60)),
    };
    let response = HttpxTransport::new()
        .send_buffered(request, 1024 * 1024, cancel)
        .await
        .unwrap_or_else(|_| panic!("key usage transport failed"));
    assert_eq!(response.status, 200, "key usage request failed");
    let body: Value = serde_json::from_slice(&response.body).expect("key usage JSON");
    let usage = body
        .pointer("/data/usage")
        .and_then(Value::as_f64)
        .expect("key usage number");
    assert!(usage.is_finite() && usage >= 0.0, "invalid key usage");
    println!("Key usage: {usage:.8}");
    if let Some(limit) = body.pointer("/data/limit").and_then(Value::as_f64) {
        assert!(limit.is_finite() && limit >= 0.0, "invalid key limit");
        println!("Key limit: {limit:.8}");
    }
    usage
}

fn assert_probabilities(answer: &Answer) {
    let values = match answer {
        Answer::Noul { noul, .. } => {
            assert!((0.0..=1.0).contains(noul));
            return;
        }
        Answer::Choice { probabilities, .. } | Answer::Score { probabilities, .. } => probabilities,
        _ => panic!("unexpected answer kind"),
    };
    if let Some(values) = values {
        assert!(values.values().all(|value| (0.0..=1.0).contains(value)));
        assert!((values.values().sum::<f64>() - 1.0).abs() <= 0.01 + f64::EPSILON);
    }
}

#[test]
fn local_asset_and_minimum_criteria_contract() {
    // These are local contract checks; they do not establish provider behavior.
    let base = json!({"model":"perplexity/pplx-decider-flash-v1.3","state":"asset1","assets":{"asset1":{"format":"png","data_base64":"AA=="}},"questions":{"answer":{"type":"noul","instructions":"classify"}}});
    let request: DecisionsRequest = serde_json::from_value(base.clone()).expect("asset request");
    assert!(api::validate_request(&request).is_ok());
    let mut embedded = base;
    embedded["state"] = json!("prefix asset1 suffix");
    let request: DecisionsRequest =
        serde_json::from_value(embedded).expect("embedded asset request");
    assert!(api::validate_request(&request).is_err());
    for question in [
        json!({"type":"choice","criteria":{"only":"One"}}),
        json!({"type":"score","criteria":[]}),
    ] {
        let request: DecisionsRequest = serde_json::from_value(
            json!({"model":"perplexity/pplx-decider-flash-v1.3","state":STATE,"questions":{"answer":question}}),
        )
        .expect("minimum criteria request");
        assert!(api::validate_request(&request).is_err());
    }
}

#[tokio::test]
async fn openrouter_decisions_live() {
    let key = std::env::var("OPENROUTER_API_KEY").unwrap_or_default();
    if std::env::var("NOKO_TEST_LIVE_OPENROUTER").as_deref() != Ok("1") || key.trim().is_empty() {
        println!("SKIPPED (NOKO_TEST_LIVE_OPENROUTER is not 1)");
        return;
    }
    let decisions_model = std::env::var("NOKO_LIVE_OPENROUTER_DECISIONS_MODEL")
        .unwrap_or_else(|_| "perplexity/pplx-decider-flash-v1.3:free".into());
    let extraction_model = std::env::var("NOKO_LIVE_OPENROUTER_EXTRACTIONS_MODEL")
        .unwrap_or_else(|_| "perplexity/pplx-decider-v1.3:free".into());
    let cancel = CancellationToken::new();
    let mut headers = HeaderMap::new();
    let mut authorization =
        HeaderValue::from_str(&format!("Bearer {key}")).expect("valid credential header");
    authorization.set_sensitive(true);
    headers.insert(AUTHORIZATION, authorization);
    let initial_usage = key_usage(&headers, &cancel).await;
    let discovery = HttpRequest {
        method: Method::GET,
        url: "https://openrouter.ai/api/v1/models?endpoints=/api/alpha/extractions".into(),
        headers: headers.clone(),
        body: Bytes::new(),
        timeout: Some(Duration::from_secs(60)),
    };
    let response = HttpxTransport::new()
        .send_buffered(discovery, 8 * 1024 * 1024, &cancel)
        .await
        .unwrap_or_else(|_| panic!("model discovery transport failed"));
    assert_eq!(response.status, 200, "model discovery failed");
    let models: Value = serde_json::from_slice(&response.body).expect("model discovery JSON");
    assert!(
        models["data"].as_array().is_some_and(|models| models
            .iter()
            .any(|model| model["id"].as_str() == Some(&extraction_model))),
        "extraction model not listed"
    );
    let mut config = ClientConfig::new(SecretString::new(key.clone()));
    config.retry.max_attempts = 1;
    let transport = Recorder::default();
    let mut total = 0.0;
    for (kind, question) in [
        (
            "noul",
            json!({"type":"noul","instructions":"Is the weather sunny?"}),
        ),
        (
            "choice",
            json!({"type":"choice","instructions":"Select the weather.","criteria":{"sunny":"Sunny","rainy":"Rainy"}}),
        ),
        (
            "score",
            json!({"type":"score","instructions":"Rate the temperature.","criteria":["cold","warm"]}),
        ),
    ] {
        let request: DecisionsRequest = serde_json::from_value(
            json!({"model":decisions_model,"state":STATE,"questions":{"answer":question}}),
        )
        .expect("decision request");
        let result = api::evaluate(request, &config, &transport, &SystemClock, &cancel).await;
        if result.is_err() {
            if let Some((status, body)) = transport.bodies.lock().expect("recording lock").pop()
                && !(200..300).contains(&status)
            {
                record(&body, &format!("{kind}_error"), &key, &mut total);
            }
            panic!("{kind} request failed");
        }
        let result = result.expect("decision result");
        let answer = result.answers.get("answer").expect("answer present");
        assert!(matches!(
            (kind, answer),
            ("noul", Answer::Noul { .. })
                | ("choice", Answer::Choice { .. })
                | ("score", Answer::Score { .. })
        ));
        assert_probabilities(answer);
        let (_, body) = transport
            .bodies
            .lock()
            .expect("recording lock")
            .pop()
            .expect("recorded body");
        record(&body, kind, &key, &mut total);
    }
    let request: ExtractionRequest = serde_json::from_value(json!({"model":extraction_model,"state":EXTRACTION_STATE,"fields":{"place":{"type":"text"},"items":{"type":"list","items":"text"}}})).expect("extraction request");
    let result = api::extract(request, &config, &transport, &SystemClock, &cancel).await;
    if result.is_err() {
        if let Some((status, body)) = transport.bodies.lock().expect("recording lock").pop()
            && !(200..300).contains(&status)
        {
            record(&body, "extraction_error", &key, &mut total);
        }
        panic!("extraction request failed");
    }
    let result = result.expect("extraction result");
    api::validate_spans(EXTRACTION_STATE, &result).expect("valid Unicode spans");
    let (_, body) = transport
        .bodies
        .lock()
        .expect("recording lock")
        .pop()
        .expect("recorded body");
    record(&body, "extraction", &key, &mut total);
    let final_usage = key_usage(&headers, &cancel).await;
    println!("Key usage change: {:.8}", final_usage - initial_usage);
    println!("Recorded four sanitized responses; cumulative response cost: {total:.8}");
    println!(
        "Asset-reference syntax and minimum criteria are checked locally only; no asset call was made."
    );
}
