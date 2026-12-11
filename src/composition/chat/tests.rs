use super::*;
use serde_json::json;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

fn fixtures(platform: &str, base: &str) -> (EventEnvelope, EventRule, EventSourceSpec, EnvMap) {
    let mut source =
        json!({"kind":platform,"id":"source","base_url":base,"token_env":"CHAT_TOKEN"});
    if platform != "telegram" {
        source["channel"] = json!("123");
    }
    let source = serde_json::from_value(source).unwrap();
    let event = EventEnvelope {
        source_id: "source".into(),
        event_id: "event".into(),
        payload: json!({"platform":platform,"channel":"123","message_id":"456"}),
        occurred_at: 0,
    };
    let rule = EventRule {
        id: "rule".into(),
        source: "source".into(),
        workflow: "workflow".into(),
        input_template: json!({}),
    };
    let env = [("CHAT_TOKEN".into(), "123:synthetic-token".into())]
        .into_iter()
        .collect();
    (event, rule, source, env)
}

fn message(authority: &ChatReplyAuthority) -> OutboundMessage {
    OutboundMessage {
        destination: authority.reply.destination.clone(),
        capability: authority.reply.capability.clone(),
        receipt: authority.receipt.clone(),
        text: "hello".into(),
    }
}

#[test]
fn trusted_local_owner_is_accepted_without_relaxing_identifiers() {
    let (event, rule, source, env) = fixtures("telegram", "http://127.0.0.1:1");
    let owner = super::super::execution::owner::local_owner();
    assert!(
        reply_authority(&event, &rule, &source, &env, owner.id(), "receipt")
            .unwrap()
            .is_some()
    );
    assert!(
        reply_authority(&event, &rule, &source, &env, "other:owner", "receipt")
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
async fn telegram_reply_via_authority() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok":true,"result":{}})))
        .expect(1)
        .mount(&server)
        .await;
    let (event, rule, source, env) = fixtures("telegram", &server.uri());
    let authority = reply_authority(&event, &rule, &source, &env, "owner", "receipt")
        .unwrap()
        .unwrap();
    assert_eq!(authority.reply.capability, "telegram.source");
    assert!(matches!(
        authority
            .connector
            .send(&message(&authority))
            .await
            .unwrap(),
        OutboundResult::Delivered
    ));
    let requests = server.received_requests().await.unwrap();
    let body: serde_json::Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(body["chat_id"], "123");
    assert_eq!(body["reply_to_message_id"], 456);
}

#[tokio::test]
async fn discord_reply_uncertain_not_retried() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with_err(|_: &wiremock::Request| {
            std::io::Error::new(std::io::ErrorKind::ConnectionReset, "synthetic disconnect")
        })
        .expect(1)
        .mount(&server)
        .await;
    let (event, rule, source, env) = fixtures("discord", &server.uri());
    let authority = reply_authority(&event, &rule, &source, &env, "owner", "receipt")
        .unwrap()
        .unwrap();
    assert!(matches!(
        authority
            .connector
            .send(&message(&authority))
            .await
            .unwrap(),
        OutboundResult::Uncertain
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn slack_reply_rejected_maps_rejected() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"ok":false,"error":"invalid_auth"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let (mut event, rule, source, env) = fixtures("slack", &server.uri());
    event.payload["message_id"] = json!("123.456");
    let authority = reply_authority(&event, &rule, &source, &env, "owner", "receipt")
        .unwrap()
        .unwrap();
    assert!(matches!(
        authority
            .connector
            .send(&message(&authority))
            .await
            .unwrap(),
        OutboundResult::Rejected
    ));
    let requests = server.received_requests().await.unwrap();
    let body: serde_json::Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(body["thread_ts"], "123.456");
}

#[tokio::test]
async fn authority_rejects_mismatched_receipt() {
    let server = MockServer::start().await;
    let (event, rule, source, env) = fixtures("telegram", &server.uri());
    let authority = reply_authority(&event, &rule, &source, &env, "owner", "receipt")
        .unwrap()
        .unwrap();
    let mut outbound = message(&authority);
    outbound.receipt = "other".into();
    assert!(matches!(
        authority.connector.send(&outbound).await.unwrap(),
        OutboundResult::Rejected
    ));
    outbound.receipt = "receipt".into();
    outbound.destination = "other".into();
    assert!(matches!(
        authority.connector.send(&outbound).await.unwrap(),
        OutboundResult::Rejected
    ));
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[test]
fn chat_credentials_never_logged() {
    let (mut event, rule, source, env) = fixtures("telegram", "http://127.0.0.1:1");
    let token = env.get("CHAT_TOKEN").unwrap();
    let mut log = String::new();
    event.payload["channel"] = json!(format!("invalid {token}"));
    let result = reply_authority_with_log(
        &event,
        &rule,
        &source,
        &env,
        "owner",
        "receipt",
        &mut |line| log.push_str(line),
    );
    assert!(result.unwrap().is_none());
    assert!(!log.contains(token));
    let client =
        noko_chat::telegram::Telegram::new("http://127.0.0.1:1", SecretString::new(token.clone()))
            .unwrap();
    let connector = ChatConnector {
        platform: Platform::Telegram(client),
        receipt: "receipt".into(),
        destination: "123".into(),
        reply_to: "456".into(),
    };
    assert!(!format!("{connector:?}").contains(token));
}
