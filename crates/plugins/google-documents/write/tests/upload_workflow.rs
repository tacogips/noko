use std::{future::Future, pin::Pin};

use bytes::Bytes;
use http::{Request, header};
use noko_httpx::{HttpDoer, HttpxClient};
use noko_plugin_gdocs_write::{
    UploadInitiationResponse, UploadInitiationTransport, UploadRequest, WriteError, WriteOperation,
    execute_upload_with,
    upload::{HttpUploadTransport, TransportError, UploadResponse, UploadTransport},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use url::Url;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

struct LoopbackInitiation {
    origin: String,
    client: HttpxClient,
}
impl UploadInitiationTransport for LoopbackInitiation {
    fn initiate<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<UploadInitiationResponse, WriteError>> + Send + 'a>>
    {
        Box::pin(async move {
            assert_eq!(request.uri().scheme_str(), Some("https"));
            assert_eq!(request.uri().host(), Some("www.googleapis.com"));
            let target = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{}{target}", self.origin).parse().unwrap();
            let response = self
                .client
                .execute(request, cancel)
                .await
                .map_err(|_| WriteError::OutcomeUnknown)?;
            Ok(UploadInitiationResponse {
                status: response.status(),
                location: response
                    .headers()
                    .get(header::LOCATION)
                    .and_then(|v| v.to_str().ok())
                    .map(str::to_owned),
            })
        })
    }
}

struct LoopbackChunk {
    endpoint: Url,
    inner: HttpUploadTransport,
}
impl UploadTransport for LoopbackChunk {
    fn send_chunk<'a>(
        &'a mut self,
        session: &'a Url,
        offset: usize,
        total: usize,
        bytes: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>> {
        assert_eq!(
            session.as_str(),
            "https://upload.googleapis.com/synthetic-session"
        );
        self.inner.send_chunk(&self.endpoint, offset, total, bytes)
    }
}

#[tokio::test]
async fn media_operations_initiate_and_transfer_once() {
    let server = MockServer::start().await;
    for (operation, ids, verb, target) in [
        (
            WriteOperation::FilesUpload,
            &[][..],
            "POST",
            "/upload/drive/v3/files",
        ),
        (
            WriteOperation::FilesReplaceContent,
            &["file"][..],
            "PATCH",
            "/upload/drive/v3/files/file",
        ),
    ] {
        let init = Mock::given(method(verb))
            .and(path(target))
            .and(query_param("uploadType", "resumable"))
            .and(query_param("fields", "id"))
            .respond_with(ResponseTemplate::new(200).insert_header(
                "location",
                "https://upload.googleapis.com/synthetic-session",
            ))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let chunk = Mock::given(method("PUT"))
            .and(path("/mock-chunk"))
            .respond_with(ResponseTemplate::new(200))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let cancel = CancellationToken::new();
        let client = LoopbackInitiation {
            origin: server.uri(),
            client: HttpxClient::default(),
        };
        let mut transport = LoopbackChunk {
            endpoint: Url::parse(&format!("{}/mock-chunk", server.uri())).unwrap(),
            inner: HttpUploadTransport::new(
                cancel.clone(),
                http::HeaderValue::from_static("Bearer synthetic-token"),
            ),
        };
        let metadata = json!({"name":"synthetic-file"});
        let request = UploadRequest {
            operation,
            ids,
            query: &[("fields", "id")],
            metadata: &metadata,
            payload: b"synthetic-content",
            bearer: "synthetic-token",
        };
        execute_upload_with(request, &client, &mut transport, &cancel)
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        let init_request = &requests[requests.len() - 2];
        let chunk_request = &requests[requests.len() - 1];
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&init_request.body).unwrap(),
            metadata
        );
        assert_eq!(
            init_request
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer synthetic-token"
        );
        assert_eq!(
            init_request
                .headers
                .get("x-upload-content-length")
                .unwrap()
                .to_str()
                .unwrap(),
            "17"
        );
        assert_eq!(
            init_request
                .headers
                .get("x-upload-content-type")
                .unwrap()
                .to_str()
                .unwrap(),
            "application/octet-stream"
        );
        assert_eq!(chunk_request.body, b"synthetic-content");
        assert_eq!(
            chunk_request
                .headers
                .get("content-range")
                .unwrap()
                .to_str()
                .unwrap(),
            "bytes 0-16/17"
        );
        assert_eq!(
            chunk_request
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer synthetic-token"
        );
        drop(chunk);
        drop(init);
    }
}

#[tokio::test]
async fn media_initiation_failures_are_terminal_and_redacted() {
    let server = MockServer::start().await;
    for (operation, ids, verb, target) in [
        (
            WriteOperation::FilesUpload,
            &[][..],
            "POST",
            "/upload/drive/v3/files",
        ),
        (
            WriteOperation::FilesReplaceContent,
            &["file"][..],
            "PATCH",
            "/upload/drive/v3/files/file",
        ),
    ] {
        for status in [400, 503] {
            let mock = Mock::given(method(verb))
                .and(path(target))
                .respond_with(ResponseTemplate::new(status).set_body_string("synthetic-secret"))
                .expect(1)
                .mount_as_scoped(&server)
                .await;
            let cancel = CancellationToken::new();
            let client = LoopbackInitiation {
                origin: server.uri(),
                client: HttpxClient::default(),
            };
            let mut transport = LoopbackChunk {
                endpoint: Url::parse(&format!("{}/mock-chunk", server.uri())).unwrap(),
                inner: HttpUploadTransport::new(
                    cancel.clone(),
                    http::HeaderValue::from_static("Bearer synthetic-token"),
                ),
            };
            let metadata = json!({"name":"synthetic-file"});
            let request = UploadRequest {
                operation,
                ids,
                query: &[],
                metadata: &metadata,
                payload: b"synthetic-content",
                bearer: "synthetic-token",
            };
            let error = execute_upload_with(request, &client, &mut transport, &cancel)
                .await
                .unwrap_err();
            if status == 400 {
                assert!(matches!(
                    error,
                    WriteError::Provider(http::StatusCode::BAD_REQUEST)
                ));
            } else {
                assert!(matches!(error, WriteError::OutcomeUnknown));
            }
            let rendered = format!("{error:?} {error}");
            assert!(!rendered.contains("synthetic-secret"));
            assert!(!rendered.contains("synthetic-token"));
            drop(mock);
        }
    }
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    assert!(requests.iter().all(|r| r.method.as_str() != "PUT"));
}
