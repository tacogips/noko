use super::*;
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn context(server: &MockServer) -> GmailCallContext {
    GmailCallContext::with_api_base(
        GmailHttpClient::with_loopback(Duration::from_secs(5), &server.uri()),
        "synthetic-secret".into(),
        CancellationToken::new(),
        1,
        Url::parse(API_BASE).unwrap(),
    )
}

#[tokio::test]
async fn get_and_mutate_use_segment_paths() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/gmail/v1/users/me/drafts/abc_123"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/upload/gmail/v1/users/me/messages/send"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
        .expect(1)
        .mount(&server)
        .await;
    let ctx = context(&server);
    assert!(!format!("{ctx:?}").contains("synthetic-secret"));
    let route = GmailPath::new("drafts")
        .unwrap()
        .segment("abc_123")
        .unwrap();
    assert_eq!(ctx.get_json(&route, &[]).await.unwrap()["ok"], true);
    let upload = GmailPath::new("messages")
        .unwrap()
        .segment("send")
        .unwrap()
        .upload()
        .query("uploadType", "media");
    assert_eq!(
        ctx.mutate_raw(Method::POST, &upload, "message/rfc822", Vec::new())
            .await
            .unwrap()["ok"],
        true
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[1].url.query(), Some("uploadType=media"));
    server.verify().await;
}

#[tokio::test]
async fn get_retries_rate_limits_until_success_or_budget_exhaustion() {
    for succeeds in [true, false] {
        let server = MockServer::start().await;
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        Mock::given(method("GET"))
            .respond_with(move |_: &wiremock::Request| {
                if calls.fetch_add(1, Ordering::SeqCst) > 0 && succeeds {
                    ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok": true}))
                } else {
                    ResponseTemplate::new(429).insert_header("Retry-After", "0")
                }
            })
            .mount(&server)
            .await;
        let result = context(&server)
            .get_json(&GmailPath::new("drafts").unwrap(), &[])
            .await;
        if succeeds {
            assert_eq!(result.unwrap()["ok"], true);
        } else {
            assert!(matches!(result, Err(GmailCallError::HttpStatus(429))));
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
}

#[tokio::test]
async fn get_stops_promptly_when_retry_after_exceeds_limit() {
    for retry_after in ["61", "18446744073709551616"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(429).insert_header("Retry-After", retry_after))
            .expect(1)
            .mount(&server)
            .await;
        let ctx = context(&server);
        let route = GmailPath::new("drafts").unwrap();
        let result = tokio::time::timeout(Duration::from_secs(2), ctx.get_json(&route, &[]))
            .await
            .expect("GET should return promptly");
        assert!(matches!(result, Err(GmailCallError::HttpStatus(429))));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn invalid_ids_never_dispatch() {
    let server = MockServer::start().await;
    let ctx = context(&server);
    for id in ["", "x/y", "x?y", "x#y", "x%20", ".."] {
        let result = async {
            let route = GmailPath::new("drafts")?.segment(id)?;
            ctx.get_json(&route, &[]).await
        }
        .await;
        assert!(matches!(result, Err(GmailCallError::InvalidArgument)));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn retries_rate_limits_and_respects_retry_after_cap() {
    for (status, body, retry_after, expected) in [
        (
            403,
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#,
            None,
            2,
        ),
        (429, "{}", None, 2),
        (
            403,
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"},{"reason":"forbidden"}]}}"#,
            None,
            1,
        ),
        (429, "{}", Some("0"), 2),
        (429, "{}", Some("61"), 1),
        (429, "{}", Some("18446744073709551616"), 1),
    ] {
        let server = MockServer::start().await;
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        Mock::given(method("POST"))
            .respond_with(move |_: &wiremock::Request| {
                if calls.fetch_add(1, Ordering::SeqCst) > 0 {
                    return ResponseTemplate::new(200)
                        .set_body_json(serde_json::json!({"ok":true}));
                }
                let mut response =
                    ResponseTemplate::new(status).set_body_raw(body, "application/json");
                if let Some(value) = retry_after {
                    response = response.insert_header("Retry-After", value);
                }
                response
            })
            .mount(&server)
            .await;
        let result = context(&server)
            .mutate_json(Method::POST, &GmailPath::new("drafts").unwrap(), None)
            .await;
        assert_eq!(result.is_ok(), expected == 2);
        assert_eq!(count.load(Ordering::SeqCst), expected);
        assert_eq!(server.received_requests().await.unwrap().len(), expected);
    }
}

#[cfg(feature = "test-support")]
#[test]
fn loopback_constructor_rejects_untrusted_origins() {
    for origin in [
        "http://example.com",
        "https://127.0.0.1",
        "http://127.0.0.1/path",
        "http://user@127.0.0.1",
    ] {
        assert!(
            GmailCallContext::with_loopback(
                origin,
                Duration::from_secs(1),
                String::new(),
                CancellationToken::new(),
                0
            )
            .is_err()
        );
    }
    assert!(
        GmailCallContext::with_loopback(
            "http://127.0.0.1:1234",
            Duration::from_secs(1),
            String::new(),
            CancellationToken::new(),
            0
        )
        .is_ok()
    );
}
