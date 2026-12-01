use super::*;
use serde_json::json;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
    sync::oneshot,
    time::timeout,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

const TOKEN: &str = "invented-calendar-token";
const AUTH: &str = "Bearer invented-calendar-token";

fn writer(server: &MockServer, retries: u8) -> CalendarWriter {
    let origin = Url::parse(&server.uri()).unwrap();
    assert_eq!(origin.scheme(), "http");
    assert!(
        origin
            .host_str()
            .unwrap()
            .parse::<std::net::IpAddr>()
            .unwrap()
            .is_loopback()
    );
    let mut writer = CalendarWriter::new(retries).unwrap();
    writer.test_origin = Some(origin);
    writer
}

#[tokio::test]
async fn mutations_use_encoded_paths_auth_and_json() {
    let server = MockServer::start().await;
    for (verb, route, status) in [
        ("POST", "/calendar/v3/calendars/team%2Fone/events", 200),
        (
            "PATCH",
            "/calendar/v3/calendars/team%2Fone/events/event%2Ftwo",
            200,
        ),
        (
            "DELETE",
            "/calendar/v3/calendars/team%2Fone/events/event%2Ftwo",
            204,
        ),
    ] {
        Mock::given(method(verb))
            .and(path(route))
            .and(header("authorization", AUTH))
            .and(header("content-type", "application/json"))
            .respond_with(if status == 200 {
                ResponseTemplate::new(status).set_body_json(json!({"id":"fixture"}))
            } else {
                ResponseTemplate::new(status)
            })
            .expect(1)
            .mount(&server)
            .await;
    }
    let w = writer(&server, 2);
    let cancel = CancellationToken::new();
    let event = json!({"summary":"synthetic", "conferenceData":{"createRequest":{"requestId":"discard-me"}}});
    assert_eq!(
        w.create("team/one", &event, TOKEN, &cancel).await.unwrap(),
        json!({"id":"fixture"})
    );
    assert_eq!(
        w.update("team/one", "event/two", &event, TOKEN, &cancel)
            .await
            .unwrap(),
        json!({"id":"fixture"})
    );
    assert_eq!(
        w.delete("team/one", "event/two", TOKEN, &cancel)
            .await
            .unwrap(),
        Value::Null
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3);
    let created: Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(created["summary"], "synthetic");
    let id = created["conferenceData"]["createRequest"]["requestId"]
        .as_str()
        .unwrap();
    assert!(uuid::Uuid::parse_str(id).is_ok());
    assert_ne!(id, "discard-me");
    assert_eq!(
        serde_json::from_slice::<Value>(&requests[1].body).unwrap(),
        event
    );
    assert!(requests[2].body.is_empty());
}

#[tokio::test]
async fn successful_responses_are_bounded_and_must_be_json() {
    for (body, succeeds) in [
        (format!("\"{}\"", "x".repeat(65_534)), true),
        (format!("\"{}\"", "x".repeat(65_535)), false),
        ("not json".to_owned(), false),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let result = writer(&server, 0)
            .create("primary", &json!({}), TOKEN, &CancellationToken::new())
            .await;
        assert_eq!(result.is_ok(), succeeds);
        if !succeeds {
            assert!(matches!(result, Err(WriteError::Response)));
        }
    }
}

#[tokio::test]
async fn retries_only_explicit_rate_limits_and_preserves_body() {
    for status in [429, 403] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(
                ResponseTemplate::new(status)
                    .set_body_json(json!({"error":{"errors":[{"reason":"rateLimitExceeded"}]}})),
            )
            .up_to_n_times(1)
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"ok"})))
            .expect(1)
            .mount(&server)
            .await;
        let event = json!({"conferenceData":{"createRequest":{}}});
        assert_eq!(
            writer(&server, 2)
                .create("primary", &event, TOKEN, &CancellationToken::new())
                .await
                .unwrap(),
            json!({"id":"ok"})
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 2);
        assert_eq!(requests[0].body, requests[1].body);
    }
}

#[tokio::test]
async fn ambiguous_and_non_rate_limit_failures_are_redacted_and_never_replayed() {
    for (status, body, unknown) in [
        (500, "synthetic secret detail", true),
        (403, "synthetic secret detail", false),
        (307, "synthetic secret detail", false),
        (429, "synthetic secret detail", false),
    ] {
        let server = MockServer::start().await;
        let mut response = ResponseTemplate::new(status)
            .set_body_string(body)
            .insert_header("location", "/redirected");
        if status == 429 {
            response = response.insert_header("retry-after", "61");
        }
        Mock::given(method("POST"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/redirected"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let err = writer(&server, 3)
            .create("primary", &json!({}), TOKEN, &CancellationToken::new())
            .await
            .unwrap_err();
        if unknown {
            assert!(matches!(err, WriteError::OutcomeUnknown));
        } else {
            assert!(matches!(err, WriteError::Status(code) if code == status));
        }
        let text = format!("{err:?} {err}");
        assert!(!text.contains(TOKEN));
        assert!(!text.contains(body));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn incomplete_mutation_response_is_cancelled_without_replay() {
    for cancel_body in [true, false] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (prefix_sent, prefix_received) = oneshot::channel();
        let (release, hold) = oneshot::channel();
        let mut writer = CalendarWriter::new(3).unwrap();
        writer.test_origin =
            Some(Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap());
        let peer = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(stream);
            let mut headers = Vec::new();
            loop {
                let start = headers.len();
                assert_ne!(stream.read_until(b'\n', &mut headers).await.unwrap(), 0);
                if &headers[start..] == b"\r\n" {
                    break;
                }
            }
            assert!(headers.starts_with(b"DELETE /calendar/v3/calendars/fixture/events/event "));
            stream
                .get_mut()
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{\"fixture\":")
                .await
                .unwrap();
            prefix_sent.send(()).unwrap();
            hold.await.unwrap();
            drop(stream);
            assert!(
                timeout(Duration::from_millis(50), listener.accept())
                    .await
                    .is_err()
            );
        });
        let cancel = CancellationToken::new();
        let request = writer.delete("fixture", "event", TOKEN, &cancel);
        tokio::pin!(request);
        timeout(Duration::from_secs(3), async {
            tokio::select! {
                result = &mut request => panic!("mutation ended before the partial response: {result:?}"),
                sent = prefix_received => sent.unwrap(),
            }
        })
        .await
        .unwrap();
        assert!(
            timeout(Duration::from_millis(50), &mut request)
                .await
                .is_err()
        );
        let error = if cancel_body {
            cancel.cancel();
            let result = timeout(Duration::from_secs(3), &mut request).await.unwrap();
            release.send(()).unwrap();
            result.unwrap_err()
        } else {
            release.send(()).unwrap();
            timeout(Duration::from_secs(3), &mut request)
                .await
                .unwrap()
                .unwrap_err()
        };
        assert!(matches!(error, WriteError::OutcomeUnknown));
        assert_eq!(error.to_string(), "mutation outcome unknown");
        peer.await.unwrap();
    }
}
