#![forbid(unsafe_code)]
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError};
use noko_plugin_gmail_mailbox::execute_mailbox_mutation;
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

#[tokio::test]
async fn every_mutation_dispatches_expected_request() {
    let cases = [
        ("modifyMessageLabels", "POST", "messages/m_1/modify"),
        ("modifyThreadLabels", "POST", "threads/m_1/modify"),
        ("batchModifyMessageLabels", "POST", "messages/batchModify"),
        ("trashMessage", "POST", "messages/m_1/trash"),
        ("untrashMessage", "POST", "messages/m_1/untrash"),
        ("trashThread", "POST", "threads/m_1/trash"),
        ("untrashThread", "POST", "threads/m_1/untrash"),
        ("deleteMessage", "DELETE", "messages/m_1"),
        ("deleteThread", "DELETE", "threads/m_1"),
        ("batchDeleteMessages", "POST", "messages/batchDelete"),
        ("createLabel", "POST", "labels"),
        ("updateLabel", "PATCH", "labels/m_1"),
        ("deleteLabel", "DELETE", "labels/m_1"),
    ];
    for (name, verb, suffix) in cases {
        let server = MockServer::start().await;
        let expected = format!("/gmail/v1/users/me/{suffix}");
        Mock::given(method(verb))
            .and(path(expected))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true})))
            .expect(1)
            .mount(&server)
            .await;
        let args = json!({"id":"m_1", "ids":["m_1"], "confirm":true, "addLabelIds":["L1"], "label":{"name":"Work"}});
        assert_eq!(
            execute_mailbox_mutation(name, &context(&server), args.as_object().unwrap())
                .await
                .unwrap()["ok"],
            true
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn invalid_identifier_is_rejected_without_dispatch() {
    let server = MockServer::start().await;
    for id in ["", "a/b", "a%2Fb", "a?b", ".."] {
        let args = json!({"id":id});
        assert!(matches!(
            execute_mailbox_mutation("trashMessage", &context(&server), args.as_object().unwrap())
                .await,
            Err(GmailCallError::InvalidArgument)
        ));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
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
        Mock::given(method("POST"))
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
        let result = execute_mailbox_mutation(
            "trashMessage",
            &context(&server),
            json!({"id":"m_1"}).as_object().unwrap(),
        )
        .await;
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
