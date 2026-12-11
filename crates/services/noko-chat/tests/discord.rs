use noko_chat::{
    ChatOutbound, ChatPoller, DiscordFilters, OutboundOutcome, OutboundReply, SecretString,
    discord::Discord,
};
use serde_json::json;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param, query_param_is_missing},
};

fn token() -> SecretString {
    SecretString::new("synthetic-token".into())
}
fn filters() -> DiscordFilters {
    DiscordFilters::new(false, false, false, None).unwrap()
}

#[tokio::test]
async fn discord_filters_require_app_id() {
    assert!(DiscordFilters::new(false, true, false, None).is_err());
    assert!(DiscordFilters::new(false, false, true, None).is_err());
    assert!(DiscordFilters::new(false, true, false, Some(String::new())).is_err());
    assert!(DiscordFilters::new(false, false, false, None).is_ok());
    let server = MockServer::start().await;
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn discord_ignore_bots_self_mention() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/channels/123/messages"))
        .and(query_param("after", "1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([
            {"id":"2","author":{"id":"bot","bot":true},"content":"bot","mentions":[{"id":"self"}]},
            {"id":"3","author":{"id":"self"},"content":"self","mentions":[{"id":"self"}]},
            {"id":"4","author":{"id":"other"},"content":"no mention","mentions":[]},
            {"id":"5","author":{"id":"user"},"content":"hello","mentions":[{"id":"self"}]}
        ])))
        .expect(1)
        .mount(&server)
        .await;
    let filters = DiscordFilters::new(true, true, true, Some("self".into())).unwrap();
    let client = Discord::new(&server.uri(), token(), "123", filters).unwrap();
    let (messages, cursor) = client.poll(Some("1"), 10).await.unwrap();
    assert_eq!(messages.len(), 1);
    assert_eq!(messages[0].author_id, "user");
    assert_eq!(cursor.as_deref(), Some("5"));
}

#[tokio::test]
async fn discord_send_rejected_on_4xx() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/channels/123/messages"))
        .and(header("authorization", "Bot synthetic-token"))
        .and(body_json(
            json!({"content":"hello","message_reference":{"message_id":"9"}}),
        ))
        .respond_with(ResponseTemplate::new(403))
        .expect(1)
        .mount(&server)
        .await;
    let client = Discord::new(&server.uri(), token(), "123", filters()).unwrap();
    let reply = OutboundReply {
        destination: "123".into(),
        reply_to: Some("9".into()),
        text: "hello".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::HttpStatus(403))
    );
}

#[tokio::test]
async fn discord_poll_after_snowflake() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/channels/123/messages")).and(query_param("after", "8")).and(query_param("limit", "10"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([{"id":"11","author":{"id":"bot","bot":true},"content":"hidden"},{"id":"9","author":{"id":"user"},"content":"hi","mentions":[]}]))).expect(1).mount(&server).await;
    let client = Discord::new(
        &server.uri(),
        token(),
        "123",
        DiscordFilters::new(true, false, false, None).unwrap(),
    )
    .unwrap();
    let (messages, cursor) = client.poll(Some("8"), 10).await.unwrap();
    assert_eq!(messages.len(), 1);
    assert_eq!(cursor.as_deref(), Some("11"));
}

#[tokio::test]
async fn discord_chained_pages_are_chronological() {
    let server = MockServer::start().await;
    for (after, ids) in [("5", ["7", "6"]), ("7", ["9", "8"])] {
        Mock::given(method("GET"))
            .and(path("/channels/123/messages"))
            .and(query_param("after", after))
            .and(query_param("limit", "2"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!([
                {"id":ids[0],"author":{"id":"u"}}, {"id":ids[1],"author":{"id":"u"}}
            ])))
            .expect(1)
            .mount(&server)
            .await;
    }
    let client = Discord::new(&server.uri(), token(), "123", filters()).unwrap();
    let (first, cursor) = client.poll(Some("5"), 2).await.unwrap();
    assert_eq!(
        first
            .iter()
            .map(|m| m.message_id.as_str())
            .collect::<Vec<_>>(),
        ["6", "7"]
    );
    let (second, cursor) = client.poll(cursor.as_deref(), 2).await.unwrap();
    assert_eq!(
        second
            .iter()
            .map(|m| m.message_id.as_str())
            .collect::<Vec<_>>(),
        ["8", "9"]
    );
    assert_eq!(cursor.as_deref(), Some("9"));
}

#[tokio::test]
async fn discord_bootstrap_watermarks_newest() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/channels/123/messages"))
        .and(query_param("limit", "1"))
        .and(query_param_is_missing("after"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!([{"id":"9","author":{"id":"u"}}])),
        )
        .expect(1)
        .mount(&server)
        .await;
    let client = Discord::new(&server.uri(), token(), "123", filters()).unwrap();
    let (messages, cursor) = client.poll(None, 10).await.unwrap();
    assert!(messages.is_empty());
    assert_eq!(cursor.as_deref(), Some("9"));
}

#[tokio::test]
async fn discord_rejects_path_traversal_without_request() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    assert!(matches!(
        Discord::new(&server.uri(), token(), "../../users/@me", filters()),
        Err(noko_chat::ChatError::InvalidChannelId)
    ));
    let client = Discord::new(&server.uri(), token(), "123", filters()).unwrap();
    let mut reply = OutboundReply {
        destination: "../../users/@me".into(),
        reply_to: None,
        text: "hi".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::InvalidDestination)
    );
    reply.destination = "123".into();
    reply.reply_to = Some("../1".into());
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::InvalidReplyId)
    );
}

#[test]
fn discord_skips_malformed_record_and_advances() {
    let (messages, cursor) = noko_chat::discord::parse_messages(
        &json!([{"id":"9","content":"missing author"}]),
        "123",
        Some("1"),
        &filters(),
    )
    .unwrap();
    assert!(messages.is_empty());
    assert_eq!(cursor.as_deref(), Some("9"));
}

#[tokio::test]
async fn discord_invalid_cursor_rejected_before_request() {
    let server = MockServer::start().await;
    let client = Discord::new(
        &server.uri(),
        token(),
        "123",
        DiscordFilters::new(false, false, false, None).unwrap(),
    )
    .unwrap();
    assert_eq!(
        client.poll(Some("../bad"), 1).await.unwrap_err(),
        noko_chat::ChatError::InvalidCursor
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}
