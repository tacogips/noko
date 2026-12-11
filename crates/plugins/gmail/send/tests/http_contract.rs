use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError};
use noko_plugin_gmail_outbound::OutboundMail;
use noko_plugin_gmail_send::{
    ForwardMode, forward_message, reply_message, send_draft, send_message,
};
use serde_json::{Value, json};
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
        subject: "subject".into(),
        text: "body".into(),
        attachments: vec![],
        in_reply_to: None,
        references: vec![],
    }
}
#[tokio::test]
async fn invalid_identifiers_never_dispatch() {
    let server = MockServer::start().await;
    let ctx = context(&server);
    for id in ["", "bad/id", "bad%2Fid", "bad?query"] {
        assert!(matches!(
            send_draft(&ctx, id).await,
            Err(GmailCallError::InvalidArgument)
        ));
        assert!(matches!(
            send_message(&ctx, &mail(), Some(id)).await,
            Err(GmailCallError::InvalidArgument)
        ));
        assert!(matches!(
            reply_message(&ctx, id, mail()).await,
            Err(GmailCallError::InvalidArgument)
        ));
        assert!(matches!(
            forward_message(&ctx, id, mail(), ForwardMode::Quoted).await,
            Err(GmailCallError::InvalidArgument)
        ));
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 0);
}
#[tokio::test]
async fn send_message_and_draft_post_json_once() {
    let server = MockServer::start().await;
    for path_str in [
        "/gmail/v1/users/me/messages/send",
        "/gmail/v1/users/me/drafts/send",
    ] {
        Mock::given(method("POST"))
            .and(path(path_str))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"sent"})))
            .expect(1)
            .mount(&server)
            .await;
    }
    let ctx = context(&server);
    assert_eq!(
        send_message(&ctx, &mail(), Some("thread_1")).await.unwrap()["id"],
        "sent"
    );
    assert_eq!(send_draft(&ctx, "draft_1").await.unwrap()["id"], "sent");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    let payload: Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(payload["threadId"], "thread_1");
    let mime = URL_SAFE_NO_PAD
        .decode(payload["raw"].as_str().unwrap())
        .unwrap();
    assert!(
        String::from_utf8(mime)
            .unwrap()
            .contains("Subject: subject")
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&requests[1].body).unwrap(),
        json!({"id":"draft_1"})
    );
}
#[tokio::test]
async fn reply_and_forward_fetch_then_send() {
    let server = MockServer::start().await;
    let metadata = json!({"threadId":"thread_1", "payload":{"headers":[{"name":"Message-ID","value":"<original@example.test>"}, {"name":"Subject","value":"Topic"}]}});
    Mock::given(method("GET"))
        .and(path("/gmail/v1/users/me/messages/reply_1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(metadata))
        .expect(1)
        .mount(&server)
        .await;
    let raw = URL_SAFE_NO_PAD.encode(b"Subject: Topic\r\nContent-Type: text/plain\r\n\r\nOriginal");
    Mock::given(method("GET"))
        .and(path("/gmail/v1/users/me/messages/forward_1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"raw":raw})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/gmail/v1/users/me/messages/send"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"sent"})))
        .expect(2)
        .mount(&server)
        .await;
    let ctx = context(&server);
    assert_eq!(
        reply_message(&ctx, "reply_1", mail()).await.unwrap()["id"],
        "sent"
    );
    assert_eq!(
        forward_message(&ctx, "forward_1", mail(), ForwardMode::Quoted)
            .await
            .unwrap()["id"],
        "sent"
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    assert_eq!(requests[2].url.query(), Some("format=raw"));
    assert!(
        requests[0]
            .url
            .as_str()
            .contains("metadataHeaders=Message-ID")
    );
}

#[tokio::test]
async fn mutation_retry_contract() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    for (status, retry_after, body, expected_count) in [
        (503, None, "{}", 1),
        (429, Some("1"), "{}", 2),
        (429, None, "{}", 2),
        (429, Some("61"), "{}", 1),
        (
            403,
            Some("0"),
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#,
            2,
        ),
        (
            403,
            Some("0"),
            r#"{"error":{"errors":[{"reason":"rateLimitExceeded"},{"reason":"forbidden"}]}}"#,
            1,
        ),
    ] {
        let server = MockServer::start().await;
        let count = Arc::new(AtomicUsize::new(0));
        let seen = Arc::clone(&count);
        Mock::given(method("POST"))
            .respond_with(move |_request: &wiremock::Request| {
                if seen.fetch_add(1, Ordering::SeqCst) > 0 {
                    return ResponseTemplate::new(200).set_body_json(json!({"id":"sent"}));
                }
                let response = ResponseTemplate::new(status).set_body_string(body);
                if let Some(value) = retry_after {
                    response.insert_header("Retry-After", value)
                } else {
                    response
                }
            })
            .mount(&server)
            .await;
        let result = send_draft(&context(&server), "draft_1").await;
        if status == 503 {
            assert!(matches!(
                result,
                Err(GmailCallError::MutationOutcomeUnknown)
            ));
        } else if expected_count == 2 {
            assert!(result.is_ok());
        } else {
            assert!(matches!(result, Err(GmailCallError::HttpStatus(_))));
        }
        assert_eq!(
            server.received_requests().await.unwrap().len(),
            expected_count
        );
    }
}

#[tokio::test]
async fn large_send_uses_resumable_media_and_enforces_cap() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/upload/gmail/v1/users/me/messages/send"))
        .respond_with(ResponseTemplate::new(200).insert_header(
            "Location",
            "https://gmail.googleapis.com/upload/session/send",
        ))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .respond_with(|request: &wiremock::Request| {
            let range = request
                .headers
                .get("content-range")
                .unwrap()
                .to_str()
                .unwrap();
            let (_, values) = range.split_once(' ').unwrap();
            let (bounds, total) = values.split_once('/').unwrap();
            let (_, end) = bounds.split_once('-').unwrap();
            let end: usize = end.parse().unwrap();
            if end + 1 == total.parse::<usize>().unwrap() {
                ResponseTemplate::new(200).set_body_json(json!({"id":"sent"}))
            } else {
                ResponseTemplate::new(308).insert_header("Range", format!("bytes=0-{end}"))
            }
        })
        .mount(&server)
        .await;
    let mut message = mail();
    message.text = "x".repeat(5 * 1024 * 1024 + 1);
    assert_eq!(
        send_message(&context(&server), &message, Some("thread_1"))
            .await
            .unwrap()["id"],
        "sent"
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[0].url.query(), Some("uploadType=resumable"));
    assert_eq!(
        serde_json::from_slice::<Value>(&requests[0].body).unwrap(),
        json!({"threadId":"thread_1"})
    );
    assert!(requests[1..].iter().all(|r| r.body.len() <= 256 * 1024));
    let count = requests.len();
    message.text = "x".repeat(25 * 1024 * 1024 + 1);
    assert!(matches!(
        send_message(&context(&server), &message, None).await,
        Err(GmailCallError::InvalidArgument)
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), count);
}
