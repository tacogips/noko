#![cfg(unix)]

mod support {
    pub mod catalog_fixture;
}

use noko_ai_agents::core::SecretString;
use noko_server::builtin_execution::{WorkflowGrants, typesafe_binding::TypeSafeGrant};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};
use support::catalog_fixture::CatalogFixture;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn run_typesafe_decision_mock() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "model":"fixture", "answers":{"question":{"type":"noul","noul":0.8}}, "usage":null
        })))
        .expect(1)
        .mount(&server)
        .await;
    let grant = TypeSafeGrant {
        credential: SecretString::new("synthetic"),
        base_url: format!("{}/v1", server.uri()),
        question_kinds: BTreeSet::from(["Noul".into()]),
        max_items: 1,
        timeout: Duration::from_secs(1),
    };
    let mut fixture = CatalogFixture::new()
        .allowed_plugins(&["noko/typesafe-decision"])
        .grants(WorkflowGrants {
            typesafe: Some(grant),
            ..Default::default()
        });
    fixture.write_workflow("fixture", json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/typesafe-decision", "version":"1", "config":{"model":"fixture", "state":"fixture", "questions":{"question":{"type":"noul", "instructions":"fixture"}}}}],
        "steps":[{"id":"s", "nodeId":"n"}]
    }));
    let result = fixture.launch("fixture", BTreeMap::new()).await;
    assert!(result.is_ok(), "{:?}", fixture.failure_reasons());
    assert_eq!(fixture.outputs("s")[0]["answers"]["question"]["noul"], 0.8);
}
