use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_ganalytics_core::secret::SecretValue;
use noko_plugin_ganalytics_read::reports::report_request;
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path},
};

#[tokio::test]
async fn report_requests_use_post_fixed_target_and_payload() {
    let cases = [
        ("gaRunReport", "runReport"),
        ("gaBatchRunReports", "batchRunReports"),
        ("gaRunPivotReport", "runPivotReport"),
        ("gaBatchRunPivotReports", "batchRunPivotReports"),
        ("gaRunRealtimeReport", "runRealtimeReport"),
        ("gaCheckCompatibility", "checkCompatibility"),
    ];
    let server = MockServer::start().await;
    let token = SecretValue::new("synthetic-token".into());
    let payload = json!({"dimensions": [{"name": "country"}]});
    for (field, action) in cases {
        let endpoint = format!("/v1beta/properties/123:{action}");
        Mock::given(method("POST"))
            .and(path(endpoint.clone()))
            .and(header("authorization", "Bearer synthetic-token"))
            .and(body_json(payload.clone()))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"rows": []})))
            .expect(1)
            .mount(&server)
            .await;
        let args = json!({"property": "properties/123", "request": payload})
            .as_object()
            .unwrap()
            .clone();
        let mut request = report_request(field, &args, &token).unwrap();
        assert_eq!(request.uri().host(), Some("analyticsdata.googleapis.com"));
        *request.uri_mut() = format!("{}{}", server.uri(), endpoint).parse().unwrap();
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        let response = client
            .execute(request, &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&read_body(response, 4096).await.unwrap())
                .unwrap(),
            json!({"rows": []})
        );
    }
}

#[test]
fn reports_reject_invalid_paths_and_unknown_operations() {
    let token = SecretValue::new("synthetic-token".into());
    for property in [
        "properties/../accounts/1",
        "accounts/123",
        "properties/123?x=1",
    ] {
        let args = json!({"property": property, "request": {}})
            .as_object()
            .unwrap()
            .clone();
        assert!(report_request("gaRunReport", &args, &token).is_err());
    }
    let args = json!({"property": "properties/123", "request": {}})
        .as_object()
        .unwrap()
        .clone();
    assert!(report_request("gaUnknown", &args, &token).is_err());
}
