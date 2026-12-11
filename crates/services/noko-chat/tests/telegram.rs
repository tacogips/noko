use noko_chat::{
    ChatOutbound, ChatPoller, OutboundOutcome, OutboundReply, SecretString, telegram::Telegram,
};
use serde_json::json;
use std::time::Duration;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, method, path, query_param},
};

fn token() -> SecretString {
    SecretString::new("123:synthetic-token".into())
}

#[tokio::test]
async fn telegram_poll_advances_offset() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/bot123:synthetic-token/getUpdates"))
        .and(query_param("offset", "3")).and(query_param("limit", "10"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"result":[{"update_id":3,"message":{"message_id":6,"chat":{"id":-20},"from":{"id":2,"is_bot":false},"text":"\u{1f600} @alice","entities":[{"type":"mention","offset":3,"length":6}]}},{"update_id":4,"edited_message":{}}]})))
        .expect(1).mount(&server).await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    let (messages, cursor) = client.poll(Some("3"), 10).await.unwrap();
    assert_eq!(messages.len(), 1);
    assert_eq!(messages[0].channel, "-20");
    assert_eq!(messages[0].mentions, ["@alice"]);
    assert_eq!(cursor.as_deref(), Some("5"));
}

#[tokio::test]
async fn telegram_send_delivered() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/bot123:synthetic-token/sendMessage"))
        .and(body_json(
            json!({"chat_id":"2","reply_to_message_id":7,"text":"hello"}),
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true})))
        .expect(1)
        .mount(&server)
        .await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    let reply = OutboundReply {
        destination: "2".into(),
        reply_to: Some("7".into()),
        text: "hello".into(),
    };
    assert_eq!(client.send(&reply).await, OutboundOutcome::Delivered);
}

#[tokio::test]
async fn telegram_send_timeout_uncertain_no_retry() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/bot123:synthetic-token/sendMessage"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_millis(300)))
        .expect(1)
        .mount(&server)
        .await;
    let client = Telegram::new(&server.uri(), token())
        .unwrap()
        .with_timeout(Duration::from_millis(50));
    let reply = OutboundReply {
        destination: "2".into(),
        reply_to: None,
        text: "hello".into(),
    };
    assert_eq!(client.send(&reply).await, OutboundOutcome::Uncertain);
}

#[tokio::test]
async fn telegram_token_never_in_error() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/bot123:synthetic-token/getUpdates"))
        .respond_with(ResponseTemplate::new(400).set_body_string("123:synthetic-token"))
        .expect(1)
        .mount(&server)
        .await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    let error = client.poll(None, 10).await.unwrap_err();
    assert!(!format!("{error:?} {error}").contains("123:synthetic-token"));

    let timeout_server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/bot123:synthetic-token/getUpdates"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_millis(300)))
        .expect(1)
        .mount(&timeout_server)
        .await;
    let timeout_client = Telegram::new(&timeout_server.uri(), token())
        .unwrap()
        .with_timeout(Duration::from_millis(50));
    let transport_error = timeout_client.poll(None, 10).await.unwrap_err();
    assert!(!format!("{transport_error:?} {transport_error}").contains("123:synthetic-token"));
}

#[tokio::test]
async fn telegram_bootstrap_drops_pending_and_text_mention() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/bot123:synthetic-token/getUpdates"))
        .and(query_param("offset", "-1"))
        .and(query_param("timeout", "0"))
        .and(query_param("limit", "1"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"ok":true,"result":[{"update_id":8}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    let (messages, cursor) = client.poll(None, 10).await.unwrap();
    assert!(messages.is_empty());
    assert_eq!(cursor.as_deref(), Some("9"));
    let (messages, _) = noko_chat::telegram::parse_updates(&json!({"ok":true,"result":[{"update_id":9,"message":{"message_id":1,"chat":{"id":1},"from":{"id":2},"text":"hello","entities":[{"type":"text_mention","user":{"id":42}}]}}]}), Some("9")).unwrap();
    assert_eq!(messages[0].mentions, ["42"]);
}

#[tokio::test]
async fn telegram_invalid_reply_rejected_without_request() {
    let server = MockServer::start().await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    let reply = OutboundReply {
        destination: "1".into(),
        reply_to: Some("invalid".into()),
        text: "hi".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::InvalidReplyId)
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn telegram_reset_after_write_is_uncertain() {
    use tokio::io::AsyncReadExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut data = [0; 8192];
        assert!(stream.read(&mut data).await.unwrap() > 0);
        stream.set_zero_linger().unwrap();
        drop(stream);
    });
    let client = Telegram::new(&format!("http://{address}"), token()).unwrap();
    let reply = OutboundReply {
        destination: "1".into(),
        reply_to: None,
        text: "hi".into(),
    };
    assert_eq!(client.send(&reply).await, OutboundOutcome::Uncertain);
    server.await.unwrap();
}

#[tokio::test]
async fn telegram_timeout_is_derived_from_client_timeout() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(query_param("timeout", "2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"result":[]})))
        .expect(1)
        .mount(&server)
        .await;
    Telegram::new(&server.uri(), token())
        .unwrap()
        .with_timeout(Duration::from_secs(3))
        .poll(Some("1"), 10)
        .await
        .unwrap();
}

#[test]
fn telegram_skips_malformed_and_reports_platform_error() {
    let (messages, cursor) = noko_chat::telegram::parse_updates(
        &json!({"ok":true,"result":[{"update_id":8,"message":{"text":"hi","from":{"id":2}}}]}),
        Some("1"),
    )
    .unwrap();
    assert!(messages.is_empty());
    assert_eq!(cursor.as_deref(), Some("9"));
    assert_eq!(
        noko_chat::telegram::parse_updates(&json!({"ok":false,"error_code":429}), None)
            .unwrap_err(),
        noko_chat::ChatError::Platform(noko_chat::PlatformError::TelegramTooManyRequests)
    );
}

#[tokio::test]
async fn telegram_http_error_body_reports_typed_platform_code() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(401).set_body_json(
            json!({"ok":false,"error_code":401,"description":"synthetic private detail"}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(403).set_body_json(
            json!({"ok":false,"error_code":403,"description":"synthetic private detail"}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    assert_eq!(
        client.poll(Some("1"), 1).await.unwrap_err(),
        noko_chat::ChatError::Platform(noko_chat::PlatformError::TelegramUnauthorized)
    );
    let reply = OutboundReply {
        destination: "1".into(),
        reply_to: None,
        text: "hello".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::Platform(
            noko_chat::PlatformError::TelegramForbidden
        ))
    );
}

#[tokio::test]
async fn telegram_invalid_cursor_and_token_are_rejected_before_request() {
    let server = MockServer::start().await;
    let client = Telegram::new(&server.uri(), token()).unwrap();
    assert_eq!(
        client.poll(Some("-1"), 1).await.unwrap_err(),
        noko_chat::ChatError::InvalidCursor
    );
    for invalid in ["123:bad/path", "123:bad?key", "abc:key", "123:", ":key"] {
        assert!(matches!(
            Telegram::new(&server.uri(), SecretString::new(invalid.into())),
            Err(noko_chat::ChatError::InvalidToken)
        ));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}
