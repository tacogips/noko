//! Explicitly enabled read-only readiness for a dedicated synthetic file.

use std::time::Duration;

use noko_plugin_gdocs_read::{ReadError, ReadOperation, execute_read};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileIdentifier {
    id: String,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GDRIVE=1 and dedicated Google Drive test credentials"]
async fn live_gdrive_file_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GDRIVE").as_deref() == Ok("1"),
        "live Google Drive test requires NOKO_TEST_LIVE_GDRIVE=1"
    );
    let token = std::env::var("NOKO_TEST_GDRIVE_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Google Drive test requires NOKO_TEST_GDRIVE_ACCESS_TOKEN")
        });
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GDRIVE_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let file_id = std::env::var("NOKO_TEST_GDRIVE_FILE_ID")
        .unwrap_or_else(|_| panic!("live Google Drive test requires NOKO_TEST_GDRIVE_FILE_ID"));
    assert!(
        !file_id.is_empty()
            && file_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')),
        "NOKO_TEST_GDRIVE_FILE_ID must contain a valid file ID"
    );
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        execute_read(
            ReadOperation::FilesGet,
            &[&file_id],
            &[("fields", "id")],
            None,
            &token,
            32 * 1024,
            &cancel,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Google Drive read timed out"));
    let body = match response {
        Ok(body) => body,
        Err(ReadError::Provider(status)) => {
            panic!("live Google Drive returned HTTP {}", status.as_u16())
        }
        Err(_) => panic!("live Google Drive read could not be verified"),
    };
    let file: FileIdentifier = serde_json::from_slice(&body)
        .unwrap_or_else(|_| panic!("live Google Drive returned an unexpected file envelope"));
    assert!(
        file.id == file_id,
        "live Google Drive returned an unexpected file identifier"
    );
}
