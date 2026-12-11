#![forbid(unsafe_code)]
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError};
use noko_plugin_gmail_draft::{create_draft, delete_draft, draft, drafts, update_draft};
use noko_plugin_gmail_outbound::OutboundMail;
use serde_json::json;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn context(server: &MockServer) -> GmailCallContext {
    GmailCallContext::with_loopback(
        &server.uri(),
        Duration::from_secs(5),
        "synthetic".into(),
        CancellationToken::new(),
        1,
    )
    .unwrap()
}
fn mail() -> OutboundMail {
    OutboundMail {
        from: "sender@example.test".into(),
        to: vec!["recipient@example.test".into()],
        cc: vec![],
        subject: "Hello".into(),
        text: "Text".into(),
        attachments: vec![],
        in_reply_to: None,
        references: vec![],
    }
}
#[tokio::test]
async fn draft_requests_and_query_encoding() {
    let server = MockServer::start().await;
    for (verb, route) in [
        ("POST", "/gmail/v1/users/me/drafts"),
        ("PUT", "/gmail/v1/users/me/drafts/d_1"),
        ("DELETE", "/gmail/v1/users/me/drafts/d_1"),
        ("GET", "/gmail/v1/users/me/drafts/d_1"),
        ("GET", "/gmail/v1/users/me/drafts"),
    ] {
        Mock::given(method(verb))
            .and(path(route))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true})))
            .expect(1)
            .mount(&server)
            .await;
    }
    let ctx = context(&server);
    assert_eq!(
        create_draft(&ctx, &mail(), Some("t_1")).await.unwrap()["ok"],
        true
    );
    assert_eq!(
        update_draft(&ctx, "d_1", &mail(), None).await.unwrap()["ok"],
        true
    );
    assert_eq!(delete_draft(&ctx, "d_1").await.unwrap()["ok"], true);
    assert_eq!(draft(&ctx, "d_1", Some("full")).await.unwrap()["ok"], true);
    assert_eq!(
        drafts(&ctx, Some(5), Some("a+/="), Some("hello world"))
            .await
            .unwrap()["ok"],
        true
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 5);
    let payload: serde_json::Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(payload["message"]["threadId"], "t_1");
    assert!(payload["message"]["raw"].is_string());
    assert_eq!(
        requests[4].url.query(),
        Some("maxResults=5&pageToken=a%2B%2F%3D&q=hello+world")
    );
}
#[tokio::test]
async fn invalid_identifiers_never_dispatch() {
    let server = MockServer::start().await;
    let ctx = context(&server);
    for id in ["", "a/b", "a%2Fb", "a?b", ".."] {
        assert!(matches!(
            delete_draft(&ctx, id).await,
            Err(GmailCallError::InvalidArgument)
        ));
        assert!(matches!(
            update_draft(&ctx, id, &mail(), None).await,
            Err(GmailCallError::InvalidArgument)
        ));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn reply_and_forward_fetch_then_create() {
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    use noko_plugin_gmail_draft::{ForwardMode, create_forward_draft, create_reply_draft};
    let server = MockServer::start().await;
    let original = json!({"threadId":"thread_1", "payload":{"headers":[{"name":"Message-ID","value":"<id@example.test>"},{"name":"Subject","value":"Topic"}]}, "raw":URL_SAFE_NO_PAD.encode(b"Subject: Topic\r\nContent-Type: text/plain\r\n\r\nOriginal")});
    Mock::given(method("GET"))
        .and(path("/gmail/v1/users/me/messages/m_1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(original))
        .expect(2)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/gmail/v1/users/me/drafts"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"draft_1"})))
        .expect(2)
        .mount(&server)
        .await;
    let ctx = context(&server);
    assert_eq!(
        create_reply_draft(&ctx, "m_1", mail()).await.unwrap()["id"],
        "draft_1"
    );
    assert_eq!(
        create_forward_draft(&ctx, "m_1", mail(), ForwardMode::Quoted)
            .await
            .unwrap()["id"],
        "draft_1"
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 4);
}

#[tokio::test]
async fn mutation_retry_contract() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    for (status, body, retry_after, expected) in [
        (503, "{}", None, 1),
        (429, "{}", Some("1"), 2),
        (429, "{}", None, 2),
        (429, "{}", Some("61"), 1),
        (429, "{}", Some("18446744073709551616"), 1),
        (
            403,
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#,
            None,
            2,
        ),
        (
            403,
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"},{"reason":"forbidden"}]}}"#,
            None,
            1,
        ),
    ] {
        let server = MockServer::start().await;
        let counter = Arc::new(AtomicUsize::new(0));
        let observed = counter.clone();
        Mock::given(method("DELETE"))
            .respond_with(move |_: &wiremock::Request| {
                if observed.fetch_add(1, Ordering::SeqCst) > 0 {
                    return ResponseTemplate::new(200).set_body_json(json!({"ok":true}));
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
        let result = delete_draft(&context(&server), "d_1").await;
        assert_eq!(result.is_ok(), expected == 2);
        if status == 503 {
            assert!(matches!(
                result,
                Err(GmailCallError::MutationOutcomeUnknown)
            ));
        }
        assert_eq!(counter.load(Ordering::SeqCst), expected);
        assert_eq!(server.received_requests().await.unwrap().len(), expected);
    }
}
