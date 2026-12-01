//! Explicitly enabled read-only readiness for a dedicated synthetic spreadsheet.

use std::time::Duration;

use noko_plugin_gdocs_read::{ReadError, ReadOperation, execute_read};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpreadsheetIdentifier {
    spreadsheet_id: String,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GSHEETS=1 and dedicated Google Sheets test credentials"]
async fn live_gsheets_spreadsheet_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GSHEETS").as_deref() == Ok("1"),
        "live Google Sheets test requires NOKO_TEST_LIVE_GSHEETS=1"
    );
    let token = std::env::var("NOKO_TEST_GSHEETS_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Google Sheets test requires NOKO_TEST_GSHEETS_ACCESS_TOKEN")
        });
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GSHEETS_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let spreadsheet_id = std::env::var("NOKO_TEST_GSHEETS_SPREADSHEET_ID").unwrap_or_else(|_| {
        panic!("live Google Sheets test requires NOKO_TEST_GSHEETS_SPREADSHEET_ID")
    });
    assert!(
        !spreadsheet_id.is_empty()
            && spreadsheet_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')),
        "NOKO_TEST_GSHEETS_SPREADSHEET_ID must contain a valid spreadsheet ID"
    );
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        execute_read(
            ReadOperation::SpreadsheetGet,
            &[&spreadsheet_id],
            &[("fields", "spreadsheetId")],
            None,
            &token,
            32 * 1024,
            &cancel,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Google Sheets read timed out"));
    let body = match response {
        Ok(body) => body,
        Err(ReadError::Provider(status)) => {
            panic!("live Google Sheets returned HTTP {}", status.as_u16())
        }
        Err(_) => panic!("live Google Sheets read could not be verified"),
    };
    let spreadsheet: SpreadsheetIdentifier = serde_json::from_slice(&body).unwrap_or_else(|_| {
        panic!("live Google Sheets returned an unexpected spreadsheet envelope")
    });
    assert!(
        spreadsheet.spreadsheet_id == spreadsheet_id,
        "live Google Sheets returned an unexpected spreadsheet identifier"
    );
}
