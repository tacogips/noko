use super::*;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, header, method, path},
};

async fn run(
    server: &MockServer,
    operation: SubscriptionOperation<'_>,
) -> Result<Value, &'static str> {
    let origin = url::Url::parse(&server.uri()).unwrap();
    assert_eq!(origin.scheme(), "http");
    assert_eq!(origin.host_str(), Some("127.0.0.1"));
    assert_eq!(origin.path(), "/");
    LOOPBACK_ORIGIN
        .scope(
            server.uri(),
            manage_subscription(
                LoginMode::Instagram,
                "123",
                "fixture-token",
                operation,
                &CancellationToken::new(),
            ),
        )
        .await
}

#[tokio::test]
async fn subscription_wire_operations_are_single_dispatch() {
    let cases = vec![(SubscriptionOperation::List, "GET", "")];
    #[cfg(feature = "subscription-write")]
    let cases = [
        cases,
        vec![
            (
                SubscriptionOperation::Subscribe(&["comments", "story_insights"]),
                "POST",
                "subscribed_fields=comments%2Cstory_insights",
            ),
            (SubscriptionOperation::Unsubscribe, "DELETE", ""),
        ],
    ]
    .concat();
    for (operation, verb, body) in cases {
        let server = MockServer::start().await;
        Mock::given(method(verb))
            .and(path("/v26.0/123/subscribed_apps"))
            .and(header("authorization", "Bearer fixture-token"))
            .and(body_string(body))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"success": true})),
            )
            .expect(1)
            .mount(&server)
            .await;
        assert_eq!(
            run(&server, operation).await.unwrap(),
            serde_json::json!({"success": true})
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert!(requests[0].url.query().is_none());
        if verb == "POST" {
            assert_eq!(
                requests[0].headers["content-type"],
                "application/x-www-form-urlencoded"
            );
        }
    }
}

#[cfg(feature = "subscription-write")]
#[tokio::test]
async fn subscription_failure_is_redacted_and_never_retried() {
    for status in [307, 500] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v26.0/123/subscribed_apps"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/unexpected")
                    .set_body_string("fixture-secret-provider-error"),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/unexpected"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        assert_eq!(
            run(&server, SubscriptionOperation::Subscribe(&["comments"])).await,
            Err("TRANSPORT_FAILED")
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
