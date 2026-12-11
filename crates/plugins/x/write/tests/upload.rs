use noko_plugin_x_core::error::XErrorCode;
use noko_plugin_x_write::upload::{
    MAX_STATUS_POLLS, ProcessingStatus, UploadTransport, upload_chunked,
};
use std::io::{self, Read};

struct Mock {
    size: usize,
    polls: usize,
    succeed_after: Option<usize>,
    fail: bool,
    finalized: bool,
    delay: u64,
    cap: u64,
}
impl UploadTransport for Mock {
    fn max_poll_delay_secs(&self) -> u64 {
        self.cap
    }
    async fn init(&mut self, _: u64, _: &str) -> Result<String, XErrorCode> {
        Ok("1".into())
    }
    async fn append(&mut self, _: &str, _: u32, bytes: &[u8]) -> Result<(), XErrorCode> {
        self.size += bytes.len();
        Ok(())
    }
    async fn finalize(&mut self, _: &str) -> Result<ProcessingStatus, XErrorCode> {
        self.finalized = true;
        Ok(if self.fail {
            ProcessingStatus::Failed
        } else {
            ProcessingStatus::Pending {
                check_after_secs: self.delay,
            }
        })
    }
    async fn status(&mut self, _: &str) -> Result<ProcessingStatus, XErrorCode> {
        self.polls += 1;
        Ok(if self.succeed_after == Some(self.polls) {
            ProcessingStatus::Succeeded
        } else {
            ProcessingStatus::Pending {
                check_after_secs: self.delay,
            }
        })
    }
}
fn mock() -> Mock {
    Mock {
        size: 0,
        polls: 0,
        succeed_after: None,
        fail: false,
        finalized: false,
        delay: 0,
        cap: 5,
    }
}
#[tokio::test]
async fn pending_succeeds_and_failed_stops() {
    let mut transport = mock();
    transport.succeed_after = Some(1);
    assert_eq!(
        upload_chunked(&b"abc"[..], &mut transport, 3, "image/png", 3, 2)
            .await
            .unwrap(),
        "1"
    );
    assert_eq!(transport.polls, 1);
    let mut transport = mock();
    transport.fail = true;
    assert_eq!(
        upload_chunked(&b"abc"[..], &mut transport, 3, "image/png", 3, 2).await,
        Err(XErrorCode::UpstreamFailure)
    );
    assert_eq!(transport.polls, 0);
}
#[tokio::test]
async fn caller_cap_limits_poll_delay() {
    let mut transport = mock();
    transport.delay = 30;
    transport.cap = 1;
    transport.succeed_after = Some(1);
    let started = std::time::Instant::now();
    assert!(
        upload_chunked(&b"x"[..], &mut transport, 1, "image/png", 1, 1)
            .await
            .is_ok()
    );
    assert!(started.elapsed() >= std::time::Duration::from_secs(1));
    assert!(started.elapsed() < std::time::Duration::from_secs(5));
}
#[tokio::test(start_paused = true)]
async fn bounded_polls() {
    let mut transport = mock();
    assert_eq!(
        upload_chunked(&b"x"[..], &mut transport, 1, "image/png", 1, 1).await,
        Err(XErrorCode::UpstreamFailure)
    );
    assert_eq!(transport.polls, MAX_STATUS_POLLS);
}
#[tokio::test]
async fn mismatched_and_oversized_sources_never_finalize() {
    for bytes in [&b"ab"[..], &b"abcd"[..]] {
        let mut transport = mock();
        assert_eq!(
            upload_chunked(bytes, &mut transport, 3, "image/png", 4, 2).await,
            Err(XErrorCode::ValidationError)
        );
        assert!(!transport.finalized);
    }
    struct NoRead;
    impl Read for NoRead {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            panic!("must not read")
        }
    }
    let mut transport = mock();
    assert_eq!(
        upload_chunked(NoRead, &mut transport, 5, "image/png", 4, 2).await,
        Err(XErrorCode::ValidationError)
    );
    assert_eq!(transport.size, 0);
}

#[tokio::test]
async fn wire_failures_stop_each_stage() {
    use noko_plugin_x_write::{attachments::upload_bearer, media::AttachmentInput};
    use serde_json::json;
    use std::time::Duration;
    use wiremock::{
        Mock as WireMock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    for failure in 0..4 {
        let server = MockServer::start().await;
        let stages = [
            (
                "POST",
                "/2/media/upload/initialize",
                json!({"data":{"id":"123"}}),
            ),
            ("POST", "/2/media/upload/123/append", json!({})),
            (
                "POST",
                "/2/media/upload/123/finalize",
                json!({"data":{"processing_info":{"state":"pending","check_after_secs":1}}}),
            ),
            (
                "GET",
                "/2/media/upload",
                json!({"data":{"processing_info":{"state":"succeeded"}}}),
            ),
        ];
        for (index, (verb, route, body)) in stages.into_iter().enumerate() {
            let response = if index == failure {
                ResponseTemplate::new(500)
            } else {
                ResponseTemplate::new(200).set_body_json(body)
            };
            WireMock::given(method(verb))
                .and(path(route))
                .respond_with(response)
                .expect(u64::from(index <= failure))
                .mount(&server)
                .await;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("a.png");
        std::fs::write(&file, b"sample").unwrap();
        let roots = json!([root]).to_string();
        let input = AttachmentInput {
            kind: "image".into(),
            file_path: file.to_string_lossy().into_owned(),
            alt_text: None,
        };
        assert_eq!(
            upload_bearer(
                &[input],
                Some(&roots),
                &server.uri(),
                "token",
                Duration::from_secs(5),
                false
            )
            .await,
            Err(XErrorCode::UpstreamFailure)
        );
    }
}

#[tokio::test]
async fn wire_status_reports_processing_failure() {
    use noko_plugin_x_write::{attachments::upload_bearer, media::AttachmentInput};
    use serde_json::json;
    use std::time::Duration;
    use wiremock::{
        Mock as WireMock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    let server = MockServer::start().await;
    for (verb, route, body) in [
        (
            "POST",
            "/2/media/upload/initialize",
            json!({"data":{"id":"123"}}),
        ),
        ("POST", "/2/media/upload/123/append", json!({})),
        (
            "POST",
            "/2/media/upload/123/finalize",
            json!({"data":{"processing_info":{"state":"pending","check_after_secs":1}}}),
        ),
        (
            "GET",
            "/2/media/upload",
            json!({"data":{"processing_info":{"state":"failed"}}}),
        ),
    ] {
        WireMock::given(method(verb))
            .and(path(route))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .expect(1)
            .mount(&server)
            .await;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("a.png");
    std::fs::write(&file, b"sample").unwrap();
    let roots = json!([root]).to_string();
    let input = AttachmentInput {
        kind: "image".into(),
        file_path: file.to_string_lossy().into_owned(),
        alt_text: None,
    };
    let result = upload_bearer(
        &[input],
        Some(&roots),
        &server.uri(),
        "token",
        Duration::from_secs(5),
        false,
    )
    .await;
    assert!(matches!(result, Err(XErrorCode::UpstreamFailure)));
}

#[tokio::test]
async fn legacy_status_pending_to_succeeded() {
    use noko_plugin_x_write::{
        media::AttachmentInput,
        oauth1::{Credentials, upload_posts},
    };
    use serde_json::json;
    use std::time::Duration;
    use wiremock::{
        Mock as WireMock, MockServer, ResponseTemplate,
        matchers::{body_string_contains, method, path, query_param},
    };

    let server = MockServer::start().await;
    for (command, response) in [
        ("INIT", json!({"media_id_string":"123"})),
        ("APPEND", json!({})),
        (
            "FINALIZE",
            json!({"processing_info":{"state":"pending","check_after_secs":1}}),
        ),
    ] {
        WireMock::given(method("POST"))
            .and(path("/1.1/media/upload.json"))
            .and(body_string_contains(command))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
    }
    WireMock::given(method("GET"))
        .and(path("/1.1/media/upload.json"))
        .and(query_param("command", "STATUS"))
        .and(query_param("media_id", "123"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"processing_info":{"state":"succeeded"}})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("a.png");
    std::fs::write(&file, b"sample").unwrap();
    let roots = json!([root]).to_string();
    let inputs = [AttachmentInput {
        kind: "image".into(),
        file_path: file.to_string_lossy().into_owned(),
        alt_text: None,
    }];
    let credentials = Credentials {
        consumer_key: "ck".into(),
        consumer_secret: "cs".into(),
        access_token: "at".into(),
        access_secret: "as".into(),
    };
    assert_eq!(
        upload_posts(
            &inputs,
            Some(&roots),
            &server.uri(),
            &credentials,
            Duration::from_secs(5)
        )
        .await,
        Ok(vec!["123".into()])
    );
}
