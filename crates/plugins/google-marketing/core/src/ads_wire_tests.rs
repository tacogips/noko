use super::*;
use serde_json::json;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path},
};

fn transport(server: &MockServer) -> AdsHttpTransport {
    let mut transport = AdsHttpTransport::new(
        SecretString::new("invented-access"),
        SecretString::new("invented-developer"),
        CancellationToken::new(),
    );
    transport.loopback_addr = Some(*server.address());
    transport
}

#[tokio::test]
async fn mutation_wire_authenticates_and_parses_response() {
    let server = MockServer::start().await;
    let body =
        json!({"validateOnly": true, "operations": [{"remove": "customers/123/campaigns/9"}]});
    Mock::given(method("POST"))
        .and(path("/v25/customers/123/campaigns:mutate"))
        .and(header("authorization", "Bearer invented-access"))
        .and(header("developer-token", "invented-developer"))
        .and(header("login-customer-id", "123"))
        .and(header("content-type", "application/json"))
        .and(body_json(body.clone()))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"results": [{"resourceName": "customers/123/campaigns/9"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let result = transport(&server)
        .post("123", "campaigns:mutate", body)
        .await
        .unwrap();
    assert_eq!(
        result["results"][0]["resourceName"],
        "customers/123/campaigns/9"
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn provider_errors_and_redirects_are_redacted_and_single_attempt() {
    for status in [429, 302] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/redirected", server.uri()))
                    .set_body_string("invented-sensitive-response"),
            )
            .expect(1)
            .mount(&server)
            .await;
        let error = transport(&server)
            .post("123", "googleAds:mutate", json!({}))
            .await
            .unwrap_err();
        assert!(matches!(error, AdsError::Status(code) if code == status));
        let shown = format!("{error:?} {error}");
        assert!(!shown.contains("invented-sensitive-response"));
        assert!(!shown.contains("invented-access"));
        assert!(!shown.contains("invented-developer"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn response_limit_and_invalid_json_are_rejected() {
    for (body, oversized) in [
        ("not-json".to_owned(), false),
        ("x".repeat(8 * 1024 * 1024 + 1), true),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let error = transport(&server)
            .post("123", "googleAds:mutate", json!({}))
            .await
            .unwrap_err();
        if oversized {
            assert!(matches!(error, AdsError::Transport));
        } else {
            assert!(matches!(error, AdsError::InvalidResponse));
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
