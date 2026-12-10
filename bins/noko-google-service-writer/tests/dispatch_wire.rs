use noko_plugin_gservice_cli::{
    bytes::Bytes,
    dispatch,
    http::{Request, Uri},
    serde_json,
};
use noko_plugin_gservice_write::{WriteOperation, build_request};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const TOKEN: &str = "invented-service-token";

fn to_loopback(server: &MockServer, mut request: Request<Bytes>) -> Request<Bytes> {
    let url = format!(
        "{}{}",
        server.uri(),
        request.uri().path_and_query().unwrap()
    );
    let uri: Uri = url.parse().unwrap();
    assert!(
        uri.host()
            .unwrap()
            .trim_start_matches('[')
            .trim_end_matches(']')
            .parse::<std::net::IpAddr>()
            .unwrap()
            .is_loopback()
    );
    *request.uri_mut() = uri;
    request
}

fn request(server: &MockServer) -> Request<Bytes> {
    let request = build_request(
        WriteOperation::ServicesBatchEnable {
            project: "synthetic-project",
            services: vec!["synthetic.googleapis.com".into()],
        },
        TOKEN,
    )
    .unwrap();
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("serviceusage.googleapis.com"));
    to_loopback(server, request)
}

#[tokio::test]
async fn mutation_dispatches_once_and_redacts_success() {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/v1/projects/synthetic-project/services:batchEnable"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(br#"{"invented-service-token":"prefix invented-service-token suffix","nested":["invented-service-token"]}"#.to_vec(), "application/json")).mount(&server).await;
    let result = dispatch(request(&server), "invented-service-token")
        .await
        .unwrap();
    let value: serde_json::Value = serde_json::from_str(&result).unwrap();
    assert_eq!(value["[REDACTED]"], "prefix [REDACTED] suffix");
    assert_eq!(value["nested"][0], "[REDACTED]");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    let received = &requests[0];
    assert_eq!(received.method.as_str(), "POST");
    assert_eq!(
        received.url.path(),
        "/v1/projects/synthetic-project/services:batchEnable"
    );
    assert_eq!(
        received
            .headers
            .get("authorization")
            .unwrap()
            .to_str()
            .unwrap(),
        "Bearer invented-service-token"
    );
    assert_eq!(
        received
            .headers
            .get("content-type")
            .unwrap()
            .to_str()
            .unwrap(),
        "application/json"
    );
    assert_eq!(
        received.body,
        br#"{"serviceIds":["synthetic.googleapis.com"]}"#
    );
}

#[tokio::test]
async fn failures_and_redirect_are_redacted_and_never_retried() {
    for (status, expected) in [
        (302, "Provider rejected request"),
        (429, "Rate limited"),
        (503, "Provider error"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1/projects/synthetic-project/services:batchEnable"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/unexpected", server.uri()))
                    .set_body_string("invented-service-token sensitive-provider-body"),
            )
            .mount(&server)
            .await;
        assert_eq!(
            dispatch(request(&server), "invented-service-token").await,
            Err(expected.to_owned())
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn successful_responses_are_bounded_and_must_be_json() {
    for (body, expected) in [
        (vec![b'x'; 1_048_577], "Provider response failed"),
        (
            b"invalid synthetic response".to_vec(),
            "Invalid provider response",
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1/projects/synthetic-project/services:batchEnable"))
            .respond_with(ResponseTemplate::new(200).set_body_raw(body, "application/json"))
            .mount(&server)
            .await;
        assert_eq!(
            dispatch(request(&server), "invented-service-token").await,
            Err(expected.to_owned())
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn quota_update_preserves_encoded_resource_segments_and_update_mask() {
    let server = MockServer::start().await;
    let request = build_request(
        WriteOperation::QuotaOverride {
            project: "synthetic-project",
            service: "synthetic.googleapis.com",
            metric: "synthetic.googleapis.com/read_requests",
            limit: "read/minute",
            override_id: Some("synthetic-override"),
            value: 42,
        },
        TOKEN,
    )
    .unwrap();
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("serviceusage.googleapis.com"));
    Mock::given(method("PATCH"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"done": true})))
        .expect(1)
        .mount(&server)
        .await;

    dispatch(to_loopback(&server, request), TOKEN)
        .await
        .unwrap();
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(
        request.url.path(),
        "/v1beta1/projects/synthetic-project/services/synthetic.googleapis.com/consumerQuotaMetrics/synthetic.googleapis.com%2Fread_requests/limits/read%2Fminute/consumerOverrides/synthetic-override"
    );
    assert_eq!(request.url.query(), Some("updateMask=overrideValue"));
    assert_eq!(request.body, br#"{"overrideValue":"42"}"#);
    assert_eq!(
        request.headers["authorization"],
        "Bearer invented-service-token"
    );
}
