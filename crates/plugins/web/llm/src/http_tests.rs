//! Production JSON request and response contracts over loopback.

use std::time::Duration;

use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
use serde_json::json;
use tokio::{net::TcpListener, time::timeout};
use url::{Position, Url};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param},
};

use super::{Error, Value, http, http_with};

const FIXTURE_ENDPOINT: &str =
    "https://llm-fixture.example.test/api/v4/inference?profile=kite%2Bsketch";
const RESPONSE_LIMIT: usize = 8 * 1024 * 1024;

async fn invoke_fixture(
    server: &MockServer,
    response: ResponseTemplate,
) -> Result<Value, Box<dyn Error + Send + Sync>> {
    let payload = json!({
        "model": "fixture-kite-extractor",
        "prompt": "Return invented kite measurements.",
        "input": { "kite": "paper" },
    });
    Mock::given(method("POST"))
        .and(path("/api/v4/inference"))
        .and(query_param("profile", "kite+sketch"))
        .and(header("content-type", "application/json"))
        .and(body_json(&payload))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;

    let base = server.uri();
    let endpoint = Url::parse(FIXTURE_ENDPOINT).expect("fixture endpoint");
    let result = timeout(
        Duration::from_secs(5),
        http_with(&endpoint, &payload, |endpoint, request, limit| async move {
            assert_eq!(endpoint.as_str(), FIXTURE_ENDPOINT);
            assert_eq!(limit, RESPONSE_LIMIT);
            let target = &endpoint[Position::BeforePath..Position::AfterQuery];
            let loopback = Url::parse(&format!("{base}{target}")).expect("fixture loopback URL");
            assert_eq!(loopback.host_str(), Some("127.0.0.1"));
            send_standalone(
                &loopback,
                request,
                limit,
                ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            )
            .await
        }),
    )
    .await
    .expect("fixture LLM request timed out");

    server.verify().await;
    let requests = server
        .received_requests()
        .await
        .expect("fixture wire requests");
    let [request] = requests.as_slice() else {
        panic!("expected exactly one JSON POST");
    };
    assert_eq!(request.url.query(), Some("profile=kite%2Bsketch"));
    assert!(!request.headers.contains_key("authorization"));
    assert!(!request.headers.contains_key("cookie"));
    result
}

#[tokio::test]
async fn http_posts_synthetic_json_and_extracts_fenced_response() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_json(json!({"choices":[{"message":{"content":"Invented answer: ```json\n{\"id\":9007199254740993,\"width\":42}\n```"}}]}));

    assert_eq!(
        invoke_fixture(&server, response).await.unwrap(),
        json!({"id":9007199254740993_u64, "width":42})
    );
}

#[tokio::test]
async fn http_returns_static_errors_for_rate_limit_and_redirect_without_replaying() {
    for status in [429, 307] {
        let server = MockServer::start().await;
        let response = ResponseTemplate::new(status)
            .insert_header("retry-after", "0")
            .insert_header("location", format!("{}/unexpected-follow", server.uri()))
            .set_body_json(json!({"diagnostic":"invented private provider detail"}));

        let result = invoke_fixture(&server, response).await;
        assert_eq!(result.unwrap_err().to_string(), "LLM HTTP request failed");
    }
}

#[tokio::test]
async fn http_rejects_response_over_the_production_byte_limit() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(200).set_body_bytes(vec![b' '; RESPONSE_LIMIT + 1]);

    let result = invoke_fixture(&server, response).await;
    assert_eq!(
        result.unwrap_err().to_string(),
        "response exceeds byte limit"
    );
}

#[tokio::test]
async fn public_http_rejects_a_loopback_endpoint_before_connecting() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = Url::parse(&format!("http://{}/private", server.local_addr().unwrap())).unwrap();
    let result = timeout(
        Duration::from_secs(2),
        http(&endpoint, &json!({"fixture":true})),
    )
    .await
    .expect("nonpublic endpoint should be rejected promptly");
    assert_eq!(result.unwrap_err().to_string(), "non-public DNS response");
    assert!(
        timeout(Duration::from_millis(30), server.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn authorized_http_sends_bearer_and_redacts_error_and_debug_output() {
    use super::http_authorized_with;

    const SECRET: &str = "synthetic-secret-for-redaction";
    for (response, deadline, expected) in [
        (
            ResponseTemplate::new(403).set_body_string(SECRET),
            Duration::from_secs(2),
            "LLM HTTP request failed",
        ),
        (
            ResponseTemplate::new(200).set_body_string(SECRET),
            Duration::from_secs(2),
            "LLM HTTP response is invalid",
        ),
        (
            ResponseTemplate::new(200).set_delay(Duration::from_millis(300)),
            Duration::from_millis(100),
            "LLM HTTP request timed out",
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/authorized"))
            .and(header("authorization", format!("Bearer {SECRET}")))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let endpoint = Url::parse(&format!("{}/authorized", server.uri())).unwrap();
        assert_eq!(endpoint.host_str(), Some("127.0.0.1"));
        let error = http_authorized_with(
            &endpoint,
            &json!({"model":"fixture"}),
            Some(SECRET),
            deadline,
            |endpoint, request, limit| async move {
                send_standalone(
                    endpoint,
                    request,
                    limit,
                    ExecContext::StandaloneCli {
                        allow_private: true,
                    },
                    true,
                )
                .await
            },
        )
        .await
        .unwrap_err();
        assert_eq!(error.to_string(), expected);
        assert!(!error.to_string().contains(SECRET));
        assert!(!format!("{error:?}").contains(SECRET));
        server.verify().await;
    }
}

#[tokio::test]
async fn authenticated_http_redacts_json_content_and_returns_typed_failure() {
    use super::http_authorized_with;
    for (secret, content, succeeds) in [
        (
            "synthetic-secret",
            r#"{"value":"synthetic-secretsynthetic-secret"}"#,
            true,
        ),
        ("null", "null", false),
        ("0", "0", false),
        ("1", "1", false),
    ] {
        let endpoint = url::Url::parse("https://llm.example.invalid/").unwrap();
        let body = serde_json::json!({});
        let output = http_authorized_with(
            &endpoint,
            &body,
            Some(secret),
            std::time::Duration::from_secs(1),
            |_, _, _| async move {
                let envelope = serde_json::json!({"choices":[{"message":{"content":content}}]});
                Ok(http::Response::new(serde_json::to_vec(&envelope).unwrap()))
            },
        )
        .await;
        if succeeds {
            let output = output.unwrap().to_string();
            assert!(!output.contains(secret));
            assert!(output.contains("[REDACTED]"));
        } else {
            assert!(
                output
                    .unwrap_err()
                    .downcast_ref::<noko_redact::RedactionFailure>()
                    .is_some()
            );
        }
    }
}
