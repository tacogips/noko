use super::{HttpxTransport, MatrixAuth, MatrixDelivery, MatrixIntake};
use serde_json::json;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path},
};

#[tokio::test]
async fn matrix_loopback_delivery_and_read_back() {
    let server = MockServer::start().await;
    let room = "!room:example";
    let content = json!({"msgtype": "m.text", "body": "synthetic message", "m.relates_to": {"rel_type": "m.thread", "event_id": "$root"}});
    Mock::given(method("PUT"))
        .and(path(
            "/_matrix/client/v3/rooms/%21room%3Aexample/send/m.room.message/txn%2F1",
        ))
        .and(header("authorization", "Bearer synthetic-token"))
        .and(body_json(content.clone()))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"event_id":"$delivered"})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/_matrix/client/v3/sync"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"next_batch":"next", "rooms":{"join":{(room):{"timeline":{"events":[{"type":"m.room.message", "event_id":"$delivered", "sender":"@remote:example", "content":content}]}}}}})))
        .expect(1)
        .mount(&server).await;
    let auth = MatrixAuth {
        homeserver: server.uri().parse().unwrap(),
        token: "synthetic-token".into(),
        room_id: room.into(),
        account_id: "synthetic-account".into(),
        local_user_id: "@local:example".into(),
    };
    let transport = HttpxTransport::default();
    let delivered = MatrixDelivery {
        auth: &auth,
        transport: &transport,
    }
    .deliver("txn/1", "synthetic message", room, Some("$root"))
    .await
    .unwrap();
    let page = MatrixIntake {
        auth: &auth,
        transport: &transport,
    }
    .poll(None)
    .await
    .unwrap();
    assert_eq!(delivered, "$delivered");
    assert_eq!(page.next_batch.as_deref(), Some("next"));
    assert_eq!(page.events.len(), 1);
    assert_eq!(page.events[0].source_event_id, delivered);
    assert_eq!(page.events[0].body, "synthetic message");
    assert_eq!(page.events[0].principal.thread_id.as_deref(), Some("$root"));
}

#[tokio::test]
async fn cancellation_interrupts_slow_http_delivery() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_delay(std::time::Duration::from_secs(5)))
        .mount(&server)
        .await;
    let cancel = tokio_util::sync::CancellationToken::new();
    let transport = HttpxTransport::new(cancel.clone());
    let auth = MatrixAuth {
        homeserver: server.uri().parse().unwrap(),
        token: "synthetic-token".into(),
        room_id: "!room:example".into(),
        account_id: "synthetic-account".into(),
        local_user_id: "@local:example".into(),
    };
    let trigger = async {
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        cancel.cancel();
    };
    let poll = async {
        MatrixIntake {
            auth: &auth,
            transport: &transport,
        }
        .poll(None)
        .await
    };
    let (_, result) = tokio::join!(
        trigger,
        tokio::time::timeout(std::time::Duration::from_secs(2), poll)
    );
    assert!(result.unwrap().is_err());
}
