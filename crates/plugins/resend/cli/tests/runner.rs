#![forbid(unsafe_code)]

use http::Method;
use noko_plugin_resend_cli::{Operation, run};
use std::collections::BTreeMap;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn executes_operation_and_scrubs_input_key() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains/example"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_raw(r#"{"name":"custom_secret"}"#, "application/json"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let env = BTreeMap::from([
        ("RESEND_BASE_URL".into(), server.uri()),
        ("RESEND_API_KEY".into(), "custom_secret".into()),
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
            "example".into(),
        ],
        &env,
        &ops,
    )
    .await;
    assert_eq!(result.code, 0);
    assert!(!result.stdout.contains("custom_secret"));
    assert!(!result.stderr.contains("custom_secret"));
}
