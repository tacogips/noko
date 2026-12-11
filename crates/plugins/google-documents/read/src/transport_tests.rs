use super::{
    ReadError, ReadOperation, authenticated_request, execute_request, execute_request_with,
};
use http::{Method, Request, StatusCode, header};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header as header_match, method, path, query_param},
};

const DOCUMENT_ID: &str = "fixture-doc-paper-kite_42";
const DOCUMENT_PATH: &str = "/v1/documents/fixture-doc-paper-kite_42";
const FIELDS: &str = "documentId,title,body";

fn fixture_request(server: &MockServer) -> Request<bytes::Bytes> {
    let mut request = authenticated_request(
        ReadOperation::DocumentGet,
        &[DOCUMENT_ID],
        &[("fields", FIELDS)],
        None,
        "fixture-docs-bearer",
    )
    .expect("construct document request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("docs.googleapis.com"));
    assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
    let target = request.uri().path_and_query().expect("document target");
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");
    request
}

async fn expect_document_read(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path(DOCUMENT_PATH))
        .and(query_param("fields", FIELDS))
        .and(header_match("authorization", "Bearer fixture-docs-bearer"))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn document_read_projects_invented_title_and_text_over_loopback() {
    let server = MockServer::start().await;
    let document = json!({
        "documentId": DOCUMENT_ID,
        "title": "Paper Kite Workshop",
        "body": {"content": [{
            "startIndex": 1,
            "endIndex": 25,
            "paragraph": {"elements": [{
                "startIndex": 1,
                "endIndex": 25,
                "textRun": {"content": "Fold the paper corners.\n"}
            }]}
        }]}
    });
    expect_document_read(&server, ResponseTemplate::new(200).set_body_json(&document)).await;

    let client = noko_plugin_gdocs_core::transport(Default::default());
    let body = execute_request_with(
        &client,
        fixture_request(&server),
        4096,
        &CancellationToken::new(),
    )
    .await
    .expect("read fixture document");
    let body: Value = serde_json::from_slice(&body).expect("parse fixture document");
    assert_eq!(body, document);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn document_read_returns_provider_redirect_without_following() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(307)
        .insert_header("location", format!("{}/unexpected-follow", server.uri()))
        .set_body_json(json!({"error": {"message": "Imaginary redirect detail"}}));
    expect_document_read(&server, response).await;

    let result = execute_request(fixture_request(&server), 4096, &CancellationToken::new()).await;
    assert!(matches!(
        result,
        Err(ReadError::Provider(StatusCode::TEMPORARY_REDIRECT))
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn document_read_returns_provider_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    let response = ResponseTemplate::new(429)
        .insert_header("retry-after", "0")
        .set_body_json(json!({"error": {"message": "Imaginary rate limit detail"}}));
    expect_document_read(&server, response).await;

    let result = execute_request(fixture_request(&server), 4096, &CancellationToken::new()).await;
    assert!(matches!(
        result,
        Err(ReadError::Provider(StatusCode::TOO_MANY_REQUESTS))
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

const SHEET_ID: &str = "fixture-sheet-moon-garden_17";
const SHEET_PATH: &str = "/v4/spreadsheets/fixture-sheet-moon-garden_17";
const SHEET_FIELDS: &str = "spreadsheetId,properties(title)";

fn sheet_request(server: &MockServer) -> Request<bytes::Bytes> {
    let mut request = authenticated_request(
        ReadOperation::SpreadsheetGet,
        &[SHEET_ID],
        &[("fields", SHEET_FIELDS)],
        None,
        "fixture-sheets-bearer",
    )
    .expect("construct spreadsheet request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("sheets.googleapis.com"));
    assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
    let target = request.uri().path_and_query().expect("spreadsheet target");
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");
    request
}

async fn expect_sheet_read(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path(SHEET_PATH))
        .and(query_param("fields", SHEET_FIELDS))
        .and(header_match(
            "authorization",
            "Bearer fixture-sheets-bearer",
        ))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn spreadsheet_read_returns_synthetic_metadata_over_loopback() {
    let server = MockServer::start().await;
    let spreadsheet = json!({"spreadsheetId": SHEET_ID, "properties": {"title": "Moon Garden"}});
    expect_sheet_read(
        &server,
        ResponseTemplate::new(200).set_body_json(&spreadsheet),
    )
    .await;
    let body = execute_request(sheet_request(&server), 4096, &CancellationToken::new())
        .await
        .expect("read fixture spreadsheet");
    assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), spreadsheet);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn spreadsheet_read_returns_provider_rate_limit_without_retrying() {
    let server = MockServer::start().await;
    expect_sheet_read(
        &server,
        ResponseTemplate::new(429).set_body_json(json!({"error": {"message": "Invented quota"}})),
    )
    .await;
    let result = execute_request(sheet_request(&server), 4096, &CancellationToken::new()).await;
    assert!(matches!(
        result,
        Err(ReadError::Provider(StatusCode::TOO_MANY_REQUESTS))
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

const DRIVE_FILE_ID: &str = "fixture-file-paper-kite_42";
const DRIVE_PATH: &str = "/drive/v3/files/fixture-file-paper-kite_42";
const DRIVE_FIELDS: &str = "id,name,mimeType";

fn drive_request(server: &MockServer) -> Request<bytes::Bytes> {
    let mut request = authenticated_request(
        ReadOperation::FilesGet,
        &[DRIVE_FILE_ID],
        &[("fields", DRIVE_FIELDS)],
        None,
        "fixture-drive-bearer",
    )
    .expect("construct drive request");
    assert_eq!(request.method(), Method::GET);
    assert_eq!(request.uri().scheme_str(), Some("https"));
    assert_eq!(request.uri().host(), Some("www.googleapis.com"));
    assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
    let target = request.uri().path_and_query().expect("drive target");
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("retarget only the origin for loopback");
    request
}

async fn expect_drive_read(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path(DRIVE_PATH))
        .and(query_param("fields", DRIVE_FIELDS))
        .and(header_match("authorization", "Bearer fixture-drive-bearer"))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn drive_read_returns_synthetic_metadata_over_loopback() {
    let server = MockServer::start().await;
    let file = json!({"id": DRIVE_FILE_ID, "name": "Paper Kite", "mimeType": "text/plain"});
    expect_drive_read(&server, ResponseTemplate::new(200).set_body_json(&file)).await;
    let body = execute_request(drive_request(&server), 4096, &CancellationToken::new())
        .await
        .expect("read fixture file");
    assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), file);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn drive_read_returns_provider_error_without_retry_or_body_disclosure() {
    let server = MockServer::start().await;
    expect_drive_read(
        &server,
        ResponseTemplate::new(429).set_body_string("synthetic sensitive provider detail"),
    )
    .await;
    let result = execute_request(drive_request(&server), 4096, &CancellationToken::new()).await;
    assert!(matches!(
        result,
        Err(ReadError::Provider(StatusCode::TOO_MANY_REQUESTS))
    ));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn drive_read_rejects_oversized_response() {
    let server = MockServer::start().await;
    expect_drive_read(
        &server,
        ResponseTemplate::new(200).set_body_string("x".repeat(1024)),
    )
    .await;
    let result = execute_request(drive_request(&server), 16, &CancellationToken::new()).await;
    assert!(matches!(result, Err(ReadError::ResponseBody)));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
