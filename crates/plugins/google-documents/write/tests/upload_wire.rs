use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

use http::HeaderValue;
use noko_plugin_gdocs_write::upload::{
    CHUNK_SIZE, HttpUploadTransport, TransportError, UploadError, UploadResponse, UploadTransport,
    resumable_upload,
};
use tokio_util::sync::CancellationToken;
use url::Url;
use wiremock::{
    Mock, MockServer, Request, ResponseTemplate,
    matchers::{method, path},
};

// Only test code maps the validated Google session to a server bound to loopback.
struct LoopbackUpload {
    transport: HttpUploadTransport,
    endpoint: Url,
}

impl LoopbackUpload {
    fn new(server: &MockServer) -> Self {
        let endpoint = Url::parse(&format!(
            "{}/upload/session?upload_id=synthetic",
            server.uri()
        ))
        .unwrap();
        assert!(
            endpoint
                .host_str()
                .unwrap()
                .parse::<std::net::IpAddr>()
                .unwrap()
                .is_loopback()
        );
        Self {
            transport: HttpUploadTransport::new(
                CancellationToken::new(),
                HeaderValue::from_static("Bearer invented-upload-token"),
            ),
            endpoint,
        }
    }
}

impl UploadTransport for LoopbackUpload {
    fn send_chunk<'a>(
        &'a mut self,
        _: &'a Url,
        offset: usize,
        total: usize,
        bytes: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>> {
        self.transport
            .send_chunk(&self.endpoint, offset, total, bytes)
    }
}

#[tokio::test]
async fn upload_encodes_chunks_and_acknowledged_progress() {
    let server = MockServer::start().await;
    let calls = Arc::new(AtomicUsize::new(0));
    let counter = calls.clone();
    Mock::given(method("PUT"))
        .and(path("/upload/session"))
        .respond_with(move |_: &Request| {
            if counter.fetch_add(1, Ordering::SeqCst) == 0 {
                ResponseTemplate::new(308).insert_header("range", "bytes=0-2")
            } else {
                ResponseTemplate::new(200).set_body_string("ignored synthetic response")
            }
        })
        .mount(&server)
        .await;
    let mut transport = LoopbackUpload::new(&server);
    assert_eq!(
        resumable_upload(
            &mut transport,
            "https://upload.googleapis.com/session",
            b"abcdef"
        )
        .await,
        Ok(())
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    for request in &requests {
        assert_eq!(request.method.as_str(), "PUT");
        assert_eq!(request.url.path(), "/upload/session");
        assert_eq!(request.url.query(), Some("upload_id=synthetic"));
        assert_eq!(
            request
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer invented-upload-token"
        );
    }
    assert_eq!(
        requests[0]
            .headers
            .get("content-range")
            .unwrap()
            .to_str()
            .unwrap(),
        "bytes 0-5/6"
    );
    assert_eq!(requests[0].body, b"abcdef");
    assert_eq!(
        requests[1]
            .headers
            .get("content-range")
            .unwrap()
            .to_str()
            .unwrap(),
        "bytes 3-5/6"
    );
    assert_eq!(requests[1].body, b"def");
}

#[tokio::test]
async fn errors_redirects_and_early_success_are_terminal_and_redacted() {
    for (status, expected) in [
        (400, UploadError::ProviderError),
        (500, UploadError::OutcomeUnknown),
        (302, UploadError::OutcomeUnknown),
        (200, UploadError::OutcomeUnknown),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("PUT"))
            .and(path("/upload/session"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/unexpected", server.uri()))
                    .set_body_string("invented-sensitive-provider-body"),
            )
            .mount(&server)
            .await;
        let mut transport = LoopbackUpload::new(&server);
        let error = resumable_upload(
            &mut transport,
            "https://upload.googleapis.com/session",
            &vec![7; CHUNK_SIZE + 1],
        )
        .await
        .unwrap_err();
        assert_eq!(error, expected);
        let rendered = format!("{error:?}");
        assert!(!rendered.contains("invented-sensitive-provider-body"));
        assert!(!rendered.contains("invented-upload-token"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn zero_progress_is_bounded_and_invalid_location_is_rejected() {
    for (location, count) in [(None, 4), (Some("http://127.0.0.1/forbidden"), 1)] {
        let server = MockServer::start().await;
        let mut reply = ResponseTemplate::new(308);
        if let Some(location) = location {
            reply = reply.insert_header("location", location);
        }
        Mock::given(method("PUT"))
            .and(path("/upload/session"))
            .respond_with(reply)
            .mount(&server)
            .await;
        let mut transport = LoopbackUpload::new(&server);
        assert_eq!(
            resumable_upload(
                &mut transport,
                "https://upload.googleapis.com/session",
                b"abc"
            )
            .await,
            Err(UploadError::ProviderError)
        );
        assert_eq!(server.received_requests().await.unwrap().len(), count);
    }
}

#[tokio::test]
async fn ambiguous_progress_headers_do_not_replay_the_chunk() {
    let progress = ResponseTemplate::new(308).insert_header("range", "bytes=0-1");
    let duplicate_range = progress.clone().append_header("range", "bytes=0-2");
    let duplicate_location = progress
        .insert_header("location", "https://upload.googleapis.com/first")
        .append_header("location", "https://upload.googleapis.com/second");
    for reply in [duplicate_range, duplicate_location] {
        let server = MockServer::start().await;
        Mock::given(method("PUT"))
            .and(path("/upload/session"))
            .respond_with(reply)
            .expect(1)
            .mount(&server)
            .await;
        let mut transport = LoopbackUpload::new(&server);
        assert_eq!(
            resumable_upload(
                &mut transport,
                "https://upload.googleapis.com/session",
                b"abcdef"
            )
            .await,
            Err(UploadError::OutcomeUnknown)
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
