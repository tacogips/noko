use super::*;
use noko_httpx::{
    HttpDoer,
    http::{self, Request},
};
use noko_plugin_gdocs_cli::{GrantInspector, inspect_grant_at, run_with_inspector};
use noko_plugin_gdocs_core::{DocProduct, DocRole};
use noko_plugin_gdocs_write::{
    UploadInitiationResponse, UploadInitiationTransport, UploadRequest, execute_upload_with,
    upload::{HttpUploadTransport, TransportError, UploadResponse, UploadTransport, Url},
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

struct Inspector(String);
impl GrantInspector for Inspector {
    fn inspect<'a>(
        &'a self,
        token: &'a str,
        scope: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<bool, ()>> + 'a>> {
        Box::pin(inspect_grant_at(&self.0, token, scope))
    }
}

struct Initiator(String);
impl UploadInitiationTransport for Initiator {
    fn initiate<'a>(
        &'a self,
        mut request: Request<noko_httpx::bytes::Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<UploadInitiationResponse, WriteError>> + Send + 'a>>
    {
        Box::pin(async move {
            assert_eq!(request.uri().host(), Some("www.googleapis.com"));
            let target = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{}{target}", self.0).parse().unwrap();
            let response = noko_plugin_gdocs_core::transport(Default::default())
                .execute(request, cancel)
                .await
                .map_err(|_| WriteError::Transport)?;
            Ok(UploadInitiationResponse {
                status: response.status(),
                location: response
                    .headers()
                    .get(http::header::LOCATION)
                    .and_then(|h| h.to_str().ok())
                    .map(str::to_owned),
            })
        })
    }
}

struct Chunks {
    transport: HttpUploadTransport,
    endpoint: Url,
}
impl UploadTransport for Chunks {
    fn send_chunk<'a>(
        &'a mut self,
        session: &'a Url,
        offset: usize,
        total: usize,
        bytes: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>> {
        assert_eq!(session.host_str(), Some("upload.googleapis.com"));
        self.transport
            .send_chunk(&self.endpoint, offset, total, bytes)
    }
}

struct LoopbackWriter(String);
impl CommandHandler for LoopbackWriter {
    fn validate(&self, command: &str, flags: &Flags) -> Result<(), String> {
        Writer.validate(command, flags)
    }
    fn handle<'a>(
        &'a self,
        command: &'a str,
        flags: &'a Flags,
        credential: &'a str,
        _: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(async move {
            let Plan::Upload { body, payload } = plan(command, flags)? else {
                return Err("COMMAND_UNAVAILABLE".into());
            };
            execute_upload_with(
                UploadRequest {
                    operation: WriteOperation::FilesUpload,
                    ids: &[],
                    query: &[],
                    metadata: &body,
                    payload: &payload,
                    bearer: credential,
                },
                &Initiator(self.0.clone()),
                &mut Chunks {
                    transport: HttpUploadTransport::new(
                        CancellationToken::new(),
                        http::HeaderValue::from_str(&format!("Bearer {credential}")).unwrap(),
                    ),
                    endpoint: Url::parse(&format!("{}/session/fixture", self.0)).unwrap(),
                },
                &CancellationToken::new(),
            )
            .await
            .map_err(error)?;
            Ok("{}".into())
        })
    }
}

#[tokio::test]
async fn writer_selects_token_and_uploads_via_resumable_loopback() {
    let home = tempfile::tempdir().unwrap();
    let input = home.path().canonicalize().unwrap().join("payload.txt");
    std::fs::write(&input, b"synthetic upload").unwrap();
    let server = MockServer::start().await;
    let scope = noko_plugin_gdocs_core::scope(DocProduct::Drive, DocRole::Writer);
    Mock::given(method("GET"))
        .and(path("/tokeninfo"))
        .and(query_param("access_token", "synthetic-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"scope":scope})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/upload/drive/v3/files"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("location", "https://upload.googleapis.com/session/fixture"),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path("/session/fixture"))
        .and(header("content-range", "bytes 0-15/16"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    let env = EnvMap::from([
        ("HOME".into(), home.path().to_string_lossy().into_owned()),
        (
            "NOKO_STATE_DIR".into(),
            home.path().join("state").to_string_lossy().into_owned(),
        ),
        (
            "NOKO_GOOGLE_DRIVE_ACCESS_TOKEN".into(),
            "synthetic-token".into(),
        ),
    ]);
    let opener = noko_oauth::PlatformBrowserOpener {
        spawner: noko_oauth::TokioProcessSpawner,
        clock: Box::new(noko_clock::SystemClock),
    };
    let args = [
        "files",
        "upload",
        "--name",
        "file",
        "--parent-id",
        "parent",
        "--mime-type",
        "text/plain",
        "--input",
        input.to_str().unwrap(),
    ]
    .map(str::to_owned);
    let response = run_with_inspector(
        DocProduct::Drive,
        DocRole::Writer,
        &args,
        &env,
        &LoopbackWriter(server.uri()),
        &opener,
        &Inspector(format!("{}/tokeninfo", server.uri())),
    )
    .await;
    assert_eq!(response.exit_code, 0, "{}", response.output);
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3);
    assert_eq!(requests[2].body, b"synthetic upload");
}

#[tokio::test]
async fn provider_response_is_scrubbed_before_returning() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"message":"before synthetic\u002dtoken after"}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let request = Request::post(server.uri())
        .body(noko_httpx::bytes::Bytes::new())
        .unwrap();
    let client = noko_plugin_gdocs_core::transport(Default::default());
    let body = noko_plugin_gdocs_write::execute_request_with(
        &client,
        request,
        1024,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let output = scrub_write_response(&body, "synthetic-token").unwrap();
    let value: Value = serde_json::from_str(&output).unwrap();
    assert!(!value.to_string().contains("synthetic-token"));
    assert!(value.to_string().contains("[REDACTED]"));
    assert!(scrub_write_response(br#"{"value":"REDACTED"}"#, "REDACTED").is_err());
}
