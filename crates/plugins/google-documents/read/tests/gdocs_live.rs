//! Explicitly enabled read-only readiness for a dedicated synthetic Google Doc.

use std::time::Duration;

use noko_plugin_gdocs_read::{ReadError, ReadOperation, execute_read};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DocumentIdentifier {
    document_id: String,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GDOCS=1 and dedicated Google Docs test credentials"]
async fn live_gdocs_document_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GDOCS").as_deref() == Ok("1"),
        "live Google Docs test requires NOKO_TEST_LIVE_GDOCS=1"
    );
    let token = std::env::var("NOKO_TEST_GDOCS_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Google Docs test requires NOKO_TEST_GDOCS_ACCESS_TOKEN"));
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GDOCS_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let document_id = std::env::var("NOKO_TEST_GDOCS_DOCUMENT_ID")
        .unwrap_or_else(|_| panic!("live Google Docs test requires NOKO_TEST_GDOCS_DOCUMENT_ID"));
    assert!(
        !document_id.is_empty()
            && document_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')),
        "NOKO_TEST_GDOCS_DOCUMENT_ID must contain a valid document ID"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        execute_read(
            ReadOperation::DocumentGet,
            &[&document_id],
            &[("fields", "documentId")],
            None,
            &token,
            32 * 1024,
            &cancel,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Google Docs read timed out"));
    let body = match response {
        Ok(body) => body,
        Err(ReadError::Provider(status)) => {
            panic!("live Google Docs returned HTTP {}", status.as_u16())
        }
        Err(_) => panic!("live Google Docs read could not be verified"),
    };
    let document: DocumentIdentifier = serde_json::from_slice(&body)
        .unwrap_or_else(|_| panic!("live Google Docs returned an unexpected document envelope"));
    assert!(
        document.document_id == document_id,
        "live Google Docs returned an unexpected document identifier"
    );
}
