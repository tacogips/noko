//! Synthetic wire tests for the actual mutation and upload paths.
use crate::async_upload::{UploadWorkflowError, upload_with};
use crate::confined_roots::ConfinedRoots;
use crate::dispatch::{Destination, execute_mutation_with};
use crate::uploads::UploadOptions;
use noko_httpx::Outcome;
use noko_plugin_notion_core::{DEFAULT_MAX_BODY_BYTES, NOTION_VERSION};
use noko_tool_kit::EnvMap;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

const TOKEN: &str = "synthetic-notion-token";
const ID: &str = "00000000-0000-4000-8000-000000000000";

fn destination(server: &MockServer) -> Destination {
    Destination {
        loopback: Some(server.uri()),
    }
}

#[tokio::test]
async fn mutation_wire_shape_and_failure_boundaries() {
    let server = MockServer::start().await;
    Mock::given(method("PATCH"))
        .and(path("/v1/pages/a%2Fb"))
        .respond_with(
            ResponseTemplate::new(429)
                .insert_header("Retry-After", "30")
                .set_body_json(json!({"code":"rate_limited", "message":"provider-secret"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let args = json!({"pageId":"a/b"});
    let error = execute_mutation_with(
        "archivePage",
        args.as_object().unwrap(),
        TOKEN,
        &CancellationToken::new(),
        &destination(&server),
    )
    .await
    .unwrap_err();
    assert_eq!(error.outcome, Outcome::Rejected);
    assert!(error.retryable);
    assert_eq!(error.retry_after, Some(30));
    assert_eq!(error.message, "Notion request failed with HTTP 429");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(request.headers["authorization"], format!("Bearer {TOKEN}"));
    assert_eq!(request.headers["notion-version"], NOTION_VERSION);
    assert_eq!(request.headers["content-type"], "application/json");
    assert_eq!(
        serde_json::from_slice::<Value>(&request.body).unwrap(),
        json!({"archived":true})
    );
}

#[tokio::test]
async fn mutation_redirect_and_oversized_response_are_single_dispatch() {
    for (response, expected) in [
        (
            ResponseTemplate::new(307).insert_header("Location", "/target"),
            "Notion request failed with HTTP 307",
        ),
        (
            ResponseTemplate::new(200).set_body_bytes(vec![b'x'; DEFAULT_MAX_BODY_BYTES + 1]),
            "Notion transport failed",
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/v1/pages"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/target"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let error = execute_mutation_with(
            "createPage",
            json!({}).as_object().unwrap(),
            TOKEN,
            &CancellationToken::new(),
            &destination(&server),
        )
        .await
        .unwrap_err();
        assert_eq!(error.message, expected);
        assert_eq!(error.outcome, Outcome::Unknown);
        assert!(!error.retryable);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn confined_upload_sends_exact_multipart_and_checks_status() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/file_uploads"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"id": ID, "status":"pending"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path(format!("/v1/file_uploads/{ID}/send")))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"id": ID, "status":"uploaded"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("sample.bin");
    let bytes = b"synthetic\0binary\xff";
    std::fs::write(&file, bytes).unwrap();
    let mut env = EnvMap::new();
    env.insert(
        "NOKO_WORKFLOW_WORKING_DIR".into(),
        dir.path().to_string_lossy().into_owned(),
    );
    let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
    let uploaded = upload_with(
        &roots,
        &file,
        UploadOptions {
            filename: None,
            content_type: None,
            kind: Some("file"),
        },
        TOKEN,
        &CancellationToken::new(),
        &destination(&server),
    )
    .await
    .unwrap();
    assert_eq!(uploaded.file_upload_id, ID);
    assert_eq!(uploaded.size_bytes, bytes.len());
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    for request in &requests {
        assert_eq!(request.headers["authorization"], format!("Bearer {TOKEN}"));
        assert_eq!(request.headers["notion-version"], NOTION_VERSION);
    }
    assert_eq!(
        serde_json::from_slice::<Value>(&requests[0].body).unwrap(),
        json!({"mode":"single_part", "filename":"sample.bin", "content_type":"application/octet-stream"})
    );
    let content_type = requests[1].headers["content-type"].to_str().unwrap();
    let boundary = content_type
        .strip_prefix("multipart/form-data; boundary=")
        .unwrap();
    let mut expected = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sample.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n").into_bytes();
    expected.extend_from_slice(bytes);
    expected.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    assert_eq!(requests[1].body, expected);
}

#[tokio::test]
async fn upload_rejects_invalid_created_status_before_send() {
    let server = MockServer::start().await;
    Mock::given(path("/v1/file_uploads"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"id": ID, "status":"uploaded"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("sample.bin");
    std::fs::write(&file, b"x").unwrap();
    let mut env = EnvMap::new();
    env.insert(
        "NOKO_WORKFLOW_WORKING_DIR".into(),
        dir.path().to_string_lossy().into_owned(),
    );
    let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
    let result = upload_with(
        &roots,
        &file,
        UploadOptions {
            filename: None,
            content_type: None,
            kind: Some("file"),
        },
        TOKEN,
        &CancellationToken::new(),
        &destination(&server),
    )
    .await;
    assert!(matches!(result, Err(UploadWorkflowError::InvalidResponse)));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn upload_send_failure_and_invalid_status_stop_without_replay() {
    for (response, expected_message) in [
        (
            ResponseTemplate::new(503).set_body_string("provider-secret"),
            Some("Notion request failed with HTTP 503"),
        ),
        (
            ResponseTemplate::new(307).insert_header("Location", "/target"),
            Some("Notion request failed with HTTP 307"),
        ),
        (
            ResponseTemplate::new(200).set_body_json(json!({"id": ID, "status":"pending"})),
            None,
        ),
        (
            ResponseTemplate::new(200).set_body_bytes(vec![b'x'; DEFAULT_MAX_BODY_BYTES + 1]),
            Some("Notion transport failed"),
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(path("/v1/file_uploads"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"id": ID, "status":"pending"})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path(format!("/v1/file_uploads/{ID}/send")))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/target"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("sample.bin");
        std::fs::write(&file, b"x").unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            dir.path().to_string_lossy().into_owned(),
        );
        let roots = ConfinedRoots::from_env(&env, &[]).unwrap();
        let result = upload_with(
            &roots,
            &file,
            UploadOptions {
                filename: None,
                content_type: None,
                kind: Some("file"),
            },
            TOKEN,
            &CancellationToken::new(),
            &destination(&server),
        )
        .await;
        match (result, expected_message) {
            (Err(UploadWorkflowError::Provider(error)), Some(message)) => {
                assert_eq!(error.message, message);
                assert_eq!(error.outcome, Outcome::Unknown);
                assert!(!error.retryable);
            }
            (Err(UploadWorkflowError::InvalidResponse), None) => {}
            (other, _) => panic!("unexpected result: {other:?}"),
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
}

#[tokio::test]
async fn mutation_success_returns_provider_json() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/pages"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id": ID})))
        .expect(1)
        .mount(&server)
        .await;
    let result = execute_mutation_with(
        "createPage",
        json!({"parent":{"page_id":ID}}).as_object().unwrap(),
        TOKEN,
        &CancellationToken::new(),
        &destination(&server),
    )
    .await
    .unwrap();
    assert_eq!(result, json!({"id": ID}));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
