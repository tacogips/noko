use super::*;
use noko_plugin_gdocs_cli::{GrantInspector, inspect_grant_at, run_with_inspector};
use noko_plugin_gdocs_core::{DocProduct, DocRole};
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

struct LoopbackReader(String);
impl CommandHandler for LoopbackReader {
    fn validate(&self, command: &str, flags: &Flags) -> Result<(), String> {
        Reader.validate(command, flags)
    }
    fn handle<'a>(
        &'a self,
        command: &'a str,
        flags: &'a Flags,
        credential: &'a str,
        _: &'a EnvMap,
    ) -> Pin<Box<dyn Future<Output = Result<String, String>> + 'a>> {
        Box::pin(dispatch_with(command, flags, credential, |mut request| {
            assert_eq!(request.uri().host(), Some("docs.googleapis.com"));
            let target = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{}{target}", self.0).parse().unwrap();
            request
        }))
    }
}

#[tokio::test]
async fn reader_command_inspects_token_then_reads_document_over_loopback() {
    let home = tempfile::tempdir().unwrap();
    let server = MockServer::start().await;
    let scope = noko_plugin_gdocs_core::scope(DocProduct::Docs, DocRole::Reader);
    Mock::given(method("GET"))
        .and(path("/tokeninfo"))
        .and(query_param("access_token", "synthetic-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"scope": scope})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/v1/documents/doc"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"documentId":"doc"})),
        )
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
            "NOKO_GOOGLE_DOCS_ACCESS_TOKEN".into(),
            "synthetic-token".into(),
        ),
    ]);
    let opener = noko_oauth::PlatformBrowserOpener {
        spawner: noko_oauth::TokioProcessSpawner,
        clock: Box::new(noko_clock::SystemClock),
    };
    let response = run_with_inspector(
        DocProduct::Docs,
        DocRole::Reader,
        &[
            "document".into(),
            "get".into(),
            "--document-id".into(),
            "doc".into(),
        ],
        &env,
        &LoopbackReader(server.uri()),
        &opener,
        &Inspector(format!("{}/tokeninfo", server.uri())),
    )
    .await;
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&response.output).unwrap()["documentId"],
        "doc"
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].url.path(), "/tokeninfo");
    assert_eq!(requests[1].url.path(), "/v1/documents/doc");
}

#[tokio::test]
async fn reader_handler_follows_pagination_over_loopback() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/drive/v3/files"))
        .and(query_param("pageToken", "second"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"files":[{"id":"two"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/drive/v3/files"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(
                serde_json::json!({"files":[{"id":"one"}],"nextPageToken":"second"}),
            ),
        )
        .with_priority(10)
        .expect(1)
        .mount(&server)
        .await;
    let flags = Flags::from([("page-all".into(), None)]);
    let output = dispatch_with("files list", &flags, "synthetic-token", |mut request| {
        assert_eq!(request.uri().host(), Some("www.googleapis.com"));
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", server.uri()).parse().unwrap();
        request
    })
    .await
    .unwrap();
    let result: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(result["pages"].as_array().unwrap().len(), 2);
    assert_eq!(result["pages"][1]["files"][0]["id"], "two");
}

#[tokio::test]
async fn provider_credentials_are_scrubbed_before_stdout_and_file_output() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v1/documents/doc"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"value":"before synthetic\u002dtoken after"}"#,
            "application/json",
        ))
        .expect(2)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let file = home.path().canonicalize().unwrap().join("output.json");
    let mut flags = Flags::new();
    flags.insert("document-id".into(), Some("doc".into()));
    for write_file in [false, true] {
        if write_file {
            flags.insert("output".into(), Some(file.to_string_lossy().into_owned()));
        }
        let output = dispatch_with("document get", &flags, "synthetic-token", |mut request| {
            let target = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{}{target}", server.uri()).parse().unwrap();
            request
        })
        .await
        .unwrap();
        let text = if write_file {
            std::fs::read_to_string(&file).unwrap()
        } else {
            output
        };
        let value: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert!(!value.to_string().contains("synthetic-token"));
        assert!(value.to_string().contains("[REDACTED]"));
    }
}

#[test]
fn provider_redaction_fails_closed_for_marker_credentials() {
    assert!(scrub_provider_output(r#"{"value":"REDACTED"}"#, "REDACTED").is_err());
}
