use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_gmail_core::context::{GmailCallContext, GmailCallError};
use noko_plugin_gmail_ingest::execute_ingest_mutation;
use serde_json::{Map, Value, json};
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
fn args(raw: &[u8]) -> Map<String, Value> {
    json!({"raw": URL_SAFE_NO_PAD.encode(raw)})
        .as_object()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn json_mutations_and_invalid_ids() {
    let server = MockServer::start().await;
    let ctx = context(&server);
    let invalid =
        json!({"raw": URL_SAFE_NO_PAD.encode(b"Subject: x\r\n\r\nbody"), "threadId": "x/y"})
            .as_object()
            .unwrap()
            .clone();
    for action in ["importMessage", "insertMessage"] {
        assert!(matches!(
            execute_ingest_mutation(action, &ctx, &invalid, None).await,
            Err(GmailCallError::InvalidArgument)
        ));
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 0);
    for (action, suffix) in [("importMessage", "import"), ("insertMessage", "insert")] {
        Mock::given(method("POST"))
            .and(path(format!("/gmail/v1/users/me/messages/{suffix}")))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"message_1"})))
            .expect(1)
            .mount(&server)
            .await;
        let result = execute_ingest_mutation(action, &ctx, &args(b"Subject: x\r\n\r\nbody"), None)
            .await
            .unwrap();
        assert_eq!(result["id"], "message_1");
    }
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    for request in requests {
        assert!(serde_json::from_slice::<Value>(&request.body).unwrap()["raw"].is_string());
    }
}

#[tokio::test]
async fn resumable_upload_has_metadata_and_chunks() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/upload/gmail/v1/users/me/messages/import"))
        .respond_with(ResponseTemplate::new(200).insert_header(
            "Location",
            "https://gmail.googleapis.com/upload/session/one",
        ))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path("/upload/session/one"))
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
            let total: usize = total.parse().unwrap();
            if end + 1 == total {
                ResponseTemplate::new(200).set_body_json(json!({"id":"uploaded"}))
            } else {
                ResponseTemplate::new(308).insert_header("Range", format!("bytes=0-{end}"))
            }
        })
        .mount(&server)
        .await;
    let mut raw = b"Subject: big\r\n\r\n".to_vec();
    raw.resize(5 * 1024 * 1024 + 1, b'x');
    let value = execute_ingest_mutation("importMessage", &context(&server), &args(&raw), None)
        .await
        .unwrap();
    assert_eq!(value["id"], "uploaded");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[0].url.query(), Some("uploadType=resumable"));
    assert_eq!(requests.len(), 22);
    assert!(
        requests[1..]
            .iter()
            .all(|request| request.body.len() <= 256 * 1024)
    );
    assert_eq!(
        requests[1..]
            .iter()
            .flat_map(|r| r.body.clone())
            .collect::<Vec<_>>(),
        raw
    );
}

#[tokio::test]
async fn interrupted_chunk_is_probed_before_resume() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).insert_header(
            "Location",
            "https://gmail.googleapis.com/upload/session/two",
        ))
        .mount(&server)
        .await;
    let calls = Arc::new(AtomicUsize::new(0));
    let seen = Arc::clone(&calls);
    Mock::given(method("PUT"))
        .respond_with(move |request: &wiremock::Request| {
            let range = request
                .headers
                .get("content-range")
                .unwrap()
                .to_str()
                .unwrap();
            let call = seen.fetch_add(1, Ordering::SeqCst);
            if call == 0 {
                return ResponseTemplate::new(308)
                    .insert_header("Range", "bytes=0-262143")
                    .set_delay(Duration::from_millis(500));
            }
            if range.starts_with("bytes */") {
                return ResponseTemplate::new(308).insert_header("Range", "bytes=0-262143");
            }
            let (_, values) = range.split_once(' ').unwrap();
            let (bounds, total) = values.split_once('/').unwrap();
            let (_, end) = bounds.split_once('-').unwrap();
            let end: usize = end.parse().unwrap();
            if end + 1 == total.parse::<usize>().unwrap() {
                ResponseTemplate::new(200).set_body_json(json!({"id":"resumed"}))
            } else {
                ResponseTemplate::new(308).insert_header("Range", format!("bytes=0-{end}"))
            }
        })
        .mount(&server)
        .await;
    let ctx = GmailCallContext::with_loopback(
        &server.uri(),
        Duration::from_millis(150),
        "synthetic".into(),
        CancellationToken::new(),
        2,
    )
    .unwrap();
    let mut raw = b"Subject: big\r\n\r\n".to_vec();
    raw.resize(5 * 1024 * 1024 + 1, b'x');
    assert_eq!(
        execute_ingest_mutation("importMessage", &ctx, &args(&raw), None)
            .await
            .unwrap()["id"],
        "resumed"
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(
        requests[2]
            .headers
            .get("content-range")
            .unwrap()
            .to_str()
            .unwrap(),
        format!("bytes */{}", raw.len())
    );
    assert_eq!(
        requests[3]
            .headers
            .get("content-range")
            .unwrap()
            .to_str()
            .unwrap(),
        format!("bytes 262144-524287/{}", raw.len())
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
        let result = execute_ingest_mutation(
            "importMessage",
            &context(&server),
            &args(b"Subject: x\r\n\r\nbody"),
            None,
        )
        .await;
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
