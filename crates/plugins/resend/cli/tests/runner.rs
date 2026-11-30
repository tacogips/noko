#![forbid(unsafe_code)]

use http::Method;
use noko_plugin_resend_cli::{Operation, run};
use std::collections::BTreeMap;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

#[tokio::test]
async fn executes_operation_and_scrubs_input_key() {
    const FAKE_KEY: &str = "re_offline_fixture_key";
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains/fixture-domain-id"))
        .and(header("authorization", "Bearer re_offline_fixture_key"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "object": "domain",
            "id": "fixture-domain-id",
            "name": "sending-fixture.invalid",
            "synthetic_echo": FAKE_KEY,
        })))
        .expect(1)
        .mount(&server)
        .await;
    let env = BTreeMap::from([
        ("RESEND_BASE_URL".into(), server.uri()),
        ("RESEND_API_KEY".into(), FAKE_KEY.into()),
    ]);
    let ops = [Operation {
        name: "domains get",
        method: Method::GET,
        path: "domains/{id}",
    }];
    let result = run(
        &[
            "domains".into(),
            "get".into(),
            "--id".into(),
            "fixture-domain-id".into(),
        ],
        &env,
        &ops,
    )
    .await;
    assert_eq!(result.code, 0);
    assert!(result.stdout.contains("sending-fixture.invalid"));
    assert!(!result.stdout.contains(FAKE_KEY));
    assert!(!result.stderr.contains(FAKE_KEY));
}
