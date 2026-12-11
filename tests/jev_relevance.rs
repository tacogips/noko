use noko::composition::relevance::{RelevanceMode, TypeSafeRelevanceFilter};
use noko_ai_agents::{core::SecretString, driver::httpturn::HttpxTransport};
use noko_server::builtin_execution::typesafe_binding::TypeSafeGrant;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn filter(
    server: &MockServer,
    timeout: Duration,
    redactor: noko_redact::Redactor,
) -> TypeSafeRelevanceFilter {
    TypeSafeRelevanceFilter::new(
        TypeSafeGrant {
            credential: SecretString::new("synthetic-secret"),
            base_url: format!("{}/v1", server.uri()),
            question_kinds: BTreeSet::from(["Noul".into(), "Score".into()]),
            max_items: 50,
            timeout,
        },
        Arc::new(HttpxTransport::new()),
        RelevanceMode::Noul,
        redactor,
    )
}
fn answers(scores: &[(&str, f64)]) -> Value {
    let values: BTreeMap<_, _> = scores
        .iter()
        .map(|(id, score)| (*id, json!({"type":"noul", "noul": score})))
        .collect();
    json!({"model":"jev-test", "answers": values, "usage": null})
}
async fn respond(server: &MockServer, body: Value) {
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .respond_with(ResponseTemplate::new(200).set_body_json(body))
        .expect(1)
        .mount(server)
        .await;
}
async fn run(
    filter: &TypeSafeRelevanceFilter,
    candidates: Vec<(String, String)>,
) -> Result<Vec<noko_search::relevance::RelevanceItem>, &'static str> {
    filter
        .filter_checked("query", candidates, 650, &CancellationToken::new())
        .await
}
fn candidate(id: &str) -> (String, String) {
    (id.into(), "snippet".into())
}

#[tokio::test]
async fn jev_filter_reranks_and_drops_below_threshold() {
    let server = MockServer::start().await;
    respond(&server, answers(&[("a", 0.7), ("b", 0.9), ("c", 0.2)])).await;
    let result = run(
        &filter(
            &server,
            Duration::from_secs(20),
            noko_redact::Redactor::new(),
        ),
        vec![candidate("a"), candidate("b"), candidate("c")],
    )
    .await
    .unwrap();
    assert_eq!(
        result
            .iter()
            .map(|item| (item.id.as_str(), item.score_milli))
            .collect::<Vec<_>>(),
        [("b", 900), ("a", 700)]
    );
}

#[tokio::test]
async fn jev_injected_ids_dropped() {
    let server = MockServer::start().await;
    respond(&server, answers(&[("a", 0.9), ("injected", 1.0)])).await;
    assert!(
        run(
            &filter(
                &server,
                Duration::from_secs(20),
                noko_redact::Redactor::new()
            ),
            vec![candidate("a")]
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn jev_out_of_range_scores_dropped() {
    let server = MockServer::start().await;
    respond(&server, answers(&[("a", 1.1)])).await;
    assert!(
        run(
            &filter(
                &server,
                Duration::from_secs(20),
                noko_redact::Redactor::new()
            ),
            vec![candidate("a")]
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn jev_candidates_capped_at_50() {
    let server = MockServer::start().await;
    let ids: Vec<_> = (0..50).map(|i| format!("item{i}")).collect();
    let scores: Vec<_> = ids.iter().map(|id| (id.as_str(), 0.8)).collect();
    respond(&server, answers(&scores)).await;
    let candidates = (0..60).map(|i| candidate(&format!("item{i}"))).collect();
    let result = run(
        &filter(
            &server,
            Duration::from_secs(20),
            noko_redact::Redactor::new(),
        ),
        candidates,
    )
    .await
    .unwrap();
    assert_eq!(result.len(), 50);
    let requests = server.received_requests().await.unwrap();
    let body: Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(body["state"]["candidates"].as_array().unwrap().len(), 50);
}

#[tokio::test]
async fn jev_snippets_redacted_in_request() {
    let server = MockServer::start().await;
    respond(&server, answers(&[("a", 0.8)])).await;
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("synthetic-sensitive-phrase");
    let snippet = format!("synthetic-sensitive-phrase{}", "x".repeat(3000));
    run(
        &filter(&server, Duration::from_secs(20), redactor),
        vec![("a".into(), snippet)],
    )
    .await
    .unwrap();
    let requests = server.received_requests().await.unwrap();
    let body: Value = serde_json::from_slice(&requests[0].body).unwrap();
    let snippet = body["state"]["candidates"][0]["snippet"].as_str().unwrap();
    assert!(!snippet.contains("synthetic-sensitive-phrase"));
    assert!(snippet.contains("[REDACTED]"));
    assert!(snippet.len() <= 2048);
}

#[tokio::test]
async fn jev_timeout_exits_1() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_millis(300)))
        .mount(&server)
        .await;
    let error = run(
        &filter(
            &server,
            Duration::from_millis(50),
            noko_redact::Redactor::new(),
        ),
        vec![candidate("a")],
    )
    .await
    .unwrap_err();
    assert_eq!(error, "Jev request timed out");
}

#[test]
fn jev_unconfigured_exits_1() {
    let home = tempfile::tempdir().unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["search", "query", "--jev-filter"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert_eq!(String::from_utf8_lossy(&output.stderr).lines().count(), 1);
}

#[test]
#[ignore = "requires explicit live TypeSafe opt-in and credentials"]
fn live_typesafe_jev() {
    if std::env::var_os("NOKO_LIVE_TYPESAFE").is_none() {
        return;
    }
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["search", "relevance", "--jev-filter"])
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
}

#[tokio::test]
async fn score_questions_share_rubric() {
    let server = MockServer::start().await;
    let score = json!({"type":"score", "score":0.8, "confidence":0.9,
        "legend":{"0":"not relevant","1":"highly relevant"},
        "probabilities":{"0":0.2,"1":0.8}});
    respond(
        &server,
        json!({"model":"jev-test", "answers":{"a":score.clone(),"b":score}, "usage":null}),
    )
    .await;
    let filter = TypeSafeRelevanceFilter::new(
        TypeSafeGrant {
            credential: SecretString::new("synthetic-secret"),
            base_url: format!("{}/v1", server.uri()),
            question_kinds: BTreeSet::from(["Score".into()]),
            max_items: 50,
            timeout: Duration::from_secs(20),
        },
        Arc::new(HttpxTransport::new()),
        RelevanceMode::Score,
        noko_redact::Redactor::new(),
    );
    run(&filter, vec![candidate("a"), candidate("b")])
        .await
        .unwrap();
    let requests = server.received_requests().await.unwrap();
    let body: Value = serde_json::from_slice(&requests[0].body).unwrap();
    let questions = body["questions"].as_object().unwrap();
    assert_eq!(questions.len(), 2);
    for question in questions.values() {
        assert_eq!(question["type"], "score");
        assert_eq!(
            question["criteria"],
            json!(["not relevant", "highly relevant"])
        );
    }
}
