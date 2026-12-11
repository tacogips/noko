use noko_chat::{
    ChatOutbound, ChatPoller, OutboundOutcome, OutboundReply, SecretString, slack::Slack,
};
use serde_json::json;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param, query_param_is_missing},
};

fn token() -> SecretString {
    SecretString::new("synthetic-token".into())
}

#[tokio::test]
async fn slack_poll_oldest_exclusive() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/conversations.history"))
        .and(header("authorization", "Bearer synthetic-token"))
        .and(query_param("channel", "C1")).and(query_param("oldest", "9.900")).and(query_param("limit", "200")).and(query_param("inclusive", "false"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"messages":[{"ts":"10.200","user":"U1","text":"hi <@U2|name>"},{"ts":"10.300","subtype":"channel_join"}]}))).expect(1).mount(&server).await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let (messages, cursor) = client.poll(Some("9.900"), 10).await.unwrap();
    assert_eq!(cursor.as_deref(), Some("10.300"));
    assert_eq!(messages[0].mentions, ["U2"]);
}

#[tokio::test]
async fn slack_thread_reply() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/chat.postMessage"))
        .and(body_json(
            json!({"channel":"C1","text":"hi","thread_ts":"10.200"}),
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true})))
        .expect(1)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let reply = OutboundReply {
        destination: "C1".into(),
        reply_to: Some("10.200".into()),
        text: "hi".into(),
    };
    assert_eq!(client.send(&reply).await, OutboundOutcome::Delivered);
}

#[tokio::test]
async fn slack_429_inbound_retries_bounded() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/conversations.history"))
        .respond_with(ResponseTemplate::new(429).insert_header("Retry-After", "0"))
        .expect(3)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    assert!(client.poll(None, 10).await.is_err());
}

#[tokio::test]
async fn outbound_text_over_limit_rejected() {
    let server = MockServer::start().await;
    let slack = Slack::new(&server.uri(), token(), "C1").unwrap();
    let mut reply = OutboundReply {
        destination: "C1".into(),
        reply_to: None,
        text: "界".repeat(40_001),
    };
    assert_eq!(
        slack.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::TextTooLong)
    );
    assert!(noko_chat::slack::send_payload(&reply).is_err());
    reply.text = "界".repeat(40_000);
    assert!(noko_chat::slack::send_payload(&reply).is_ok());
    reply.destination = "123".into();
    reply.text = "界".repeat(2_001);
    assert!(noko_chat::discord::send_payload(&reply).is_err());
    reply.text = "界".repeat(2_000);
    assert!(noko_chat::discord::send_payload(&reply).is_ok());
    reply.text = "界".repeat(4_097);
    assert!(noko_chat::telegram::send_payload(&reply).is_err());
    reply.text = "界".repeat(4_096);
    assert!(noko_chat::telegram::send_payload(&reply).is_ok());
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn slack_poll_collects_all_pages_before_advancing_cursor() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/conversations.history"))
        .and(query_param("oldest", "9.000"))
        .and(query_param("cursor", "page-two"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "ok": true,
            "messages": [{"ts":"10.000","user":"U1","text":"older"}],
            "response_metadata": {"next_cursor":""}
        })))
        .with_priority(1)
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/conversations.history"))
        .and(query_param("oldest", "9.000"))
        .and(query_param_is_missing("cursor"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "ok": true,
            "messages": [{"ts":"12.000","user":"U2","text":"newer"}],
            "response_metadata": {"next_cursor":"page-two"}
        })))
        .expect(1)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let (messages, cursor) = client.poll(Some("9.000"), 10).await.unwrap();
    assert_eq!(messages.len(), 2);
    assert!(
        messages
            .iter()
            .any(|message| message.message_id == "10.000")
    );
    assert!(
        messages
            .iter()
            .any(|message| message.message_id == "12.000")
    );
    assert_eq!(cursor.as_deref(), Some("12.000"));
}

#[tokio::test]
async fn slack_send_ok_false_rejected() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/chat.postMessage"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"ok":false,"error":"channel_not_found"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let reply = OutboundReply {
        destination: "C1".into(),
        reply_to: None,
        text: "hi".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::Platform(
            noko_chat::PlatformError::ChannelNotFound
        ))
    );
}

#[tokio::test]
async fn slack_bootstrap_only_reads_newest() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/conversations.history")).and(query_param("limit", "1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"messages":[{"ts":"42.000","user":"U1"}],"has_more":true,"response_metadata":{"next_cursor":"older"}})))
        .expect(1).mount(&server).await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let (messages, cursor) = client.poll(None, 10).await.unwrap();
    assert!(messages.is_empty());
    assert_eq!(cursor.as_deref(), Some("42.000"));
}

#[tokio::test]
async fn slack_5xx_inbound_retries_and_send_429_rejected() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/conversations.history"))
        .respond_with(ResponseTemplate::new(503))
        .expect(3)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/chat.postMessage"))
        .respond_with(ResponseTemplate::new(429))
        .expect(1)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    assert!(client.poll(Some("1.000"), 10).await.is_err());
    let reply = OutboundReply {
        destination: "C1".into(),
        reply_to: None,
        text: "hi".into(),
    };
    assert_eq!(
        client.send(&reply).await,
        OutboundOutcome::Rejected(noko_chat::RejectReason::HttpStatus(429))
    );
}

#[tokio::test]
async fn slack_bounded_pages_do_not_skip_older_messages() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(query_param("oldest", "1.000"))
        .and(query_param_is_missing("cursor"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"messages":[{"ts":"5.000","user":"u"},{"ts":"4.000","user":"u"}],"response_metadata":{"next_cursor":"next"}}))).expect(1).mount(&server).await;
    Mock::given(method("GET"))
        .and(query_param("oldest", "1.000"))
        .and(query_param("cursor", "next"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"ok":true,"messages":[{"ts":"3.000","user":"u"},{"ts":"2.000","user":"u"}]}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let (messages, cursor) = client.poll(Some("1.000"), 2).await.unwrap();
    assert_eq!(
        messages
            .iter()
            .map(|m| m.cursor.as_str())
            .collect::<Vec<_>>(),
        ["2.000", "3.000"]
    );
    assert_eq!(cursor.as_deref(), Some("3.000"));
}

#[tokio::test]
async fn slack_page_cap_fails_without_advancing() {
    let server = MockServer::start().await;
    for i in 0..10 {
        let mut mock = Mock::given(method("GET")).and(path("/conversations.history"));
        mock = if i == 0 {
            mock.and(query_param_is_missing("cursor"))
        } else {
            mock.and(query_param("cursor", (i - 1).to_string()))
        };
        mock.respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"ok":true,"messages":[],"response_metadata":{"next_cursor":i.to_string()}}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    }
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    assert_eq!(
        client.poll(Some("1.000000"), 2).await.unwrap_err(),
        noko_chat::ChatError::InvalidResponse
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 10);
}

#[test]
fn slack_platform_error_is_typed() {
    assert_eq!(
        noko_chat::slack::parse_history(&json!({"ok":false,"error":"not_in_channel"}), "C", None)
            .unwrap_err(),
        noko_chat::ChatError::Platform(noko_chat::PlatformError::NotInChannel)
    );
}

#[tokio::test]
async fn slack_backlog_drains_without_skips() {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/conversations.history"))
        .respond_with(|request: &wiremock::Request| {
            let params: std::collections::HashMap<_, _> = request.url.query_pairs().into_owned().collect();
            let oldest: u64 = params["oldest"].split('.').next().unwrap().parse().unwrap();
            let latest: u64 = params.get("latest").map(|x| x.split('.').next().unwrap().parse().unwrap()).unwrap_or(u64::MAX);
            let cursor = params.get("cursor").and_then(|v| v.parse::<usize>().ok()).unwrap_or(0);
            // The offset is applied against the full ordered result.
            let all: Vec<_> = (1..=2500_u64).filter(|n| *n > oldest && *n < latest).rev().collect();
            let batch: Vec<_> = all.iter().skip(cursor).take(200).map(|n| json!({"ts":format!("{n}.000000"),"user":"U","text":"x"})).collect();
            let next = if cursor + 200 < all.len() { (cursor + 200).to_string() } else { String::new() };
            ResponseTemplate::new(200).set_body_json(json!({"ok":true,"messages":batch,"has_more":!next.is_empty(),"response_metadata":{"next_cursor":next}}))
        }).mount(&server).await;
    let client = Slack::new(&server.uri(), token(), "C1").unwrap();
    let mut cursor = "0.000000".to_string();
    let mut ids = Vec::new();
    for _ in 0..10 {
        let before = server.received_requests().await.unwrap().len();
        let (messages, next) = client.poll(Some(&cursor), 250).await.unwrap();
        assert!(server.received_requests().await.unwrap().len() - before <= 138);
        ids.extend(messages.into_iter().map(|m| m.message_id));
        cursor = next.unwrap();
    }
    // The bounded window may return fewer than the requested limit; continue draining.
    while ids.len() < 2500 {
        let (messages, next) = client.poll(Some(&cursor), 250).await.unwrap();
        assert!(!messages.is_empty());
        ids.extend(messages.into_iter().map(|m| m.message_id));
        cursor = next.unwrap();
    }
    assert_eq!(
        ids,
        (1..=2500)
            .map(|n| format!("{n}.000000"))
            .collect::<Vec<_>>()
    );
}

#[test]
fn slack_skips_malformed_timestamp() {
    let (messages, cursor) = noko_chat::slack::parse_history(
        &json!({"ok":true,"messages":[{"ts":"broken","user":"U"},{"ts":"2.000000","user":"U"}]}),
        "C",
        Some("1.000000"),
    )
    .unwrap();
    assert_eq!(messages.len(), 1);
    assert_eq!(cursor.as_deref(), Some("2.000000"));
}

#[tokio::test]
async fn slack_invalid_cursor_rejected_before_request() {
    let server = MockServer::start().await;
    let client = Slack::new(&server.uri(), token(), "C").unwrap();
    assert_eq!(
        client.poll(Some("invalid"), 1).await.unwrap_err(),
        noko_chat::ChatError::InvalidCursor
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}
