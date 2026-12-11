#![cfg(unix)]
mod support {
    pub mod catalog_fixture;
}
use noko_ai_agents::core::SecretString;
use noko_server::builtin_execution::{
    WorkflowGrants, openrouter_decisions_binding::OpenRouterDecisionsGrant,
    typesafe_binding::TypeSafeGrant,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};
use support::catalog_fixture::CatalogFixture;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

async fn run_case(
    config: Value,
    response: Value,
    request_count: u64,
    kinds: &[&str],
    with_typesafe: bool,
    expected_failure: Option<&str>,
) {
    run_case_with_grants(
        config,
        response,
        request_count,
        kinds,
        with_typesafe,
        true,
        expected_failure,
    )
    .await;
}

async fn run_case_with_grants(
    config: Value,
    response: Value,
    request_count: u64,
    kinds: &[&str],
    with_typesafe: bool,
    with_openrouter: bool,
    expected_failure: Option<&str>,
) {
    let provider = config.get("provider").cloned();
    let fields = config.get("fields").cloned();
    let mut expected_answers = response.get("answers").cloned();
    // The typed decisions answer serializes an absent optional confidence as null.
    // Keep the mock response absent so this also tests the provider's optional field.
    if config.get("decisionProvider").and_then(Value::as_str) != Some("typesafe")
        && config.get("route").and_then(Value::as_str) != Some("extractions")
        && let Some(answers) = expected_answers.as_mut().and_then(Value::as_object_mut)
    {
        for answer in answers.values_mut().filter_map(Value::as_object_mut) {
            if answer.get("type").and_then(Value::as_str) == Some("noul") {
                answer.entry("confidence").or_insert(Value::Null);
            }
        }
    }
    let server = MockServer::start().await;
    let endpoint = if config.get("decisionProvider").and_then(Value::as_str) == Some("typesafe") {
        "/systemone"
    } else if config.get("route").and_then(Value::as_str) == Some("extractions") {
        "/api/alpha/extractions"
    } else {
        "/api/alpha/decisions"
    };
    Mock::given(method("POST"))
        .and(path(endpoint))
        .respond_with(ResponseTemplate::new(200).set_body_json(response))
        .expect(request_count)
        .mount(&server)
        .await;
    let grant = OpenRouterDecisionsGrant {
        credential: SecretString::new("synthetic"),
        base_url: format!("{}/api", server.uri()),
        allow_loopback_http: true,
        allowed_models: BTreeSet::from([
            "perplexity/pplx-decider-v1.3".into(),
            "typesafe/jev-1.14".into(),
        ]),
        question_kinds: kinds.iter().map(|s| (*s).to_owned()).collect(),
        extraction_models: BTreeSet::from(["perplexity/pplx-decider-v1.3".into()]),
        max_items: 1,
        timeout: Duration::from_secs(2),
    };
    let typesafe = with_typesafe.then(|| TypeSafeGrant {
        credential: SecretString::new("synthetic"),
        base_url: server.uri(),
        question_kinds: BTreeSet::from(["Noul".into()]),
        max_items: 1,
        timeout: Duration::from_secs(2),
    });
    let mut fixture = CatalogFixture::new()
        .allowed_plugins(&["noko/typesafe-decision"])
        .allow_sdk_loopback()
        .grants(WorkflowGrants {
            typesafe,
            openrouter_decisions: with_openrouter.then_some(grant),
            ..Default::default()
        });
    fixture.write_workflow("fixture", json!({"id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/typesafe-decision", "version":"1", "config":config}], "steps":[{"id":"s", "nodeId":"n"}]}));
    let result = fixture.launch("fixture", BTreeMap::new()).await;
    if let Some(reason) = expected_failure {
        let error = result.err().expect("workflow should fail");
        assert_eq!(error.code, "EXECUTION_FAILED");
        assert_eq!(error.message, "Workflow execution failed");
        assert_eq!(fixture.last_session_failure_reasons(), vec![reason]);
    } else {
        result.expect("workflow should succeed");
        let outputs = fixture.outputs("s");
        assert_eq!(outputs.len(), 1);
        assert_eq!(
            outputs[0]["answers"],
            expected_answers.expect("expected answers")
        );
        let requests = server.received_requests().await.expect("recorded requests");
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].headers["authorization"], "Bearer synthetic");
        if provider.is_some() || fields.is_some() {
            let body: Value = serde_json::from_slice(&requests[0].body).expect("JSON request");
            if let Some(provider) = provider {
                assert_eq!(body["provider"], provider);
                assert!(body.get("decisionProvider").is_none());
            }
            if let Some(fields) = fields {
                assert_eq!(body["fields"], fields);
            }
        }
    }
}
fn input() -> Value {
    json!({"model":"perplexity/pplx-decider-v1.3", "state":"fixture", "questions":{"question":{"type":"noul", "instructions":"fixture"}}})
}
fn response(answer: Value) -> Value {
    json!({"model":"perplexity/pplx-decider-v1.3", "answers":{"question":answer}, "usage":{"input_tokens":1,"output_tokens":1}})
}
const INVALID: &str =
    "plugin execution failed: adapter: invalid or unauthorized OpenRouter decisions request";

#[tokio::test]
async fn success_and_refusal() {
    run_case(
        input(),
        response(json!({"type":"noul", "noul":0.8})),
        1,
        &["Noul"],
        false,
        None,
    )
    .await;
    run_case(
        input(),
        response(json!({"type":"noul", "noul":0.8, "confidence":0.7})),
        1,
        &["Noul"],
        false,
        None,
    )
    .await;
    run_case(
        input(),
        response(json!({"type":"refusal"})),
        1,
        &["Noul"],
        false,
        Some("plugin execution failed: adapter: refusal"),
    )
    .await;
}
#[tokio::test]
async fn unauthorized_requests_fail_before_send() {
    let mut model = input();
    model["model"] = json!("other");
    run_case(model, json!({}), 0, &["Noul"], false, Some(INVALID)).await;
    run_case(input(), json!({}), 0, &["Score"], false, Some(INVALID)).await;
    run_case(input(), json!({}), 0, &["Noul"], true,
        Some("plugin execution failed: adapter: decision provider selection is ambiguous or unavailable")).await;
    let mut box_input = input();
    box_input["questions"]["question"] = json!({"type":"box", "instructions":"fixture"});
    run_case(box_input, json!({}), 0, &["Box"], false, Some(INVALID)).await;
}

#[tokio::test]
async fn extraction_requires_capable_model() {
    let mut extraction = json!({"route":"extractions", "model":"perplexity/pplx-decider-v1.3", "state":"fixture", "fields":{"field":{"type":"text"}}});
    let response = json!({"model":"perplexity/pplx-decider-v1.3", "answers":{"field":{"type":"text", "value":"fixture", "span":[0,7]}}, "usage":{"input_tokens":1,"output_tokens":1}});
    run_case(extraction.clone(), response, 1, &["Noul"], false, None).await;
    extraction["model"] = json!("typesafe/jev-1.14");
    run_case(extraction, json!({}), 0, &["Noul"], false, Some(INVALID)).await;
}

#[tokio::test]
async fn selector_and_upstream_routing_are_independent() {
    let mut config = input();
    config["decisionProvider"] = json!("openrouter");
    config["provider"] = json!({"order":["synthetic"], "allow_fallbacks":false});
    run_case(
        config.clone(),
        response(json!({"type":"noul", "noul":0.8})),
        1,
        &["Noul"],
        true,
        None,
    )
    .await;
    config["provider"] = json!({"allow_fallbacks":"false"});
    run_case(config, json!({}), 0, &["Noul"], true, Some(INVALID)).await;
}

#[tokio::test]
async fn typesafe_accepts_common_noul_question_shape() {
    let mut config = input();
    config["decisionProvider"] = json!("typesafe");
    config["route"] = json!("decisions");
    run_case(
        config,
        response(json!({"type":"noul", "noul":0.8})),
        1,
        &["Noul"],
        true,
        None,
    )
    .await;
}

#[tokio::test]
async fn typesafe_rejects_openrouter_only_noul_without_instructions() {
    let mut config = input();
    config["decisionProvider"] = json!("typesafe");
    config["questions"]["question"] =
        json!({"type":"noul", "criteria":{"true":"yes", "false":"no"}});
    run_case(
        config,
        json!({}),
        0,
        &["Noul"],
        true,
        Some("plugin execution failed: adapter: invalid or unauthorized decision request"),
    )
    .await;
}

#[tokio::test]
async fn implicit_typesafe_rejects_noul_without_instructions() {
    let mut config = input();
    config["questions"]["question"] =
        json!({"type":"noul", "criteria":{"true":"yes", "false":"no"}});
    run_case_with_grants(
        config,
        json!({}),
        0,
        &["Noul"],
        true,
        false,
        Some("plugin execution failed: adapter: invalid or unauthorized decision request"),
    )
    .await;
}

#[tokio::test]
async fn extraction_list_text_binding_and_unsupported_perplexity_types() {
    let mut extraction = json!({
        "route": "extractions",
        "model": "perplexity/pplx-decider-v1.3",
        "state": "Alice",
        "fields": {"field": {"type": "list", "items": "text"}}
    });
    let response = json!({
        "model": "perplexity/pplx-decider-v1.3",
        "answers": {"field": {"type": "list", "value": ["Alice"], "spans": [[0, 5]]}},
        "usage": {"input_tokens": 1, "output_tokens": 1}
    });
    run_case(extraction.clone(), response, 1, &["Noul"], false, None).await;

    for item_type in ["number", "date"] {
        extraction["fields"]["field"]["items"] = json!(item_type);
        run_case(
            extraction.clone(),
            json!({}),
            0,
            &["Noul"],
            false,
            Some(INVALID),
        )
        .await;
        extraction["fields"]["field"] = json!({"type": item_type});
        run_case(
            extraction.clone(),
            json!({}),
            0,
            &["Noul"],
            false,
            Some(INVALID),
        )
        .await;
        extraction["fields"]["field"] = json!({"type": "list", "items": "text"});
    }
}
