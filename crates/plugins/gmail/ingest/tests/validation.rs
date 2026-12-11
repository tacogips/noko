#![forbid(unsafe_code)]
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_gmail_core::{
    GmailMode, GmailOpKind,
    client::GmailHttpClient,
    context::{GmailCallContext, GmailCallError},
    mode_allows,
};
use noko_plugin_gmail_ingest::{ConfinedReader, execute_ingest_mutation, ingest_catalog_entries};
use serde_json::json;
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;

fn context() -> GmailCallContext {
    let cancel = CancellationToken::new();
    cancel.cancel();
    GmailCallContext::new(
        GmailHttpClient::new(Duration::from_secs(1)),
        "synthetic".into(),
        cancel,
        0,
    )
}
struct Reader(Vec<u8>);
impl ConfinedReader for Reader {
    fn read(&self, _: &Path, _: usize) -> Result<Vec<u8>, GmailCallError> {
        Ok(self.0.clone())
    }
}
#[tokio::test]
async fn rejects_invalid_inputs_before_dispatch() {
    let ctx = context();
    let raw = URL_SAFE_NO_PAD.encode(b"Subject: test\r\n\r\nbody");
    for id in [
        "",
        "abc/trash",
        "abc/attachments/x",
        "a?b",
        "a#b",
        "%2f",
        "..",
    ] {
        for key in ["threadId", "labelIds"] {
            let mut args = json!({"raw": raw}).as_object().unwrap().clone();
            args.insert(
                key.into(),
                if key == "threadId" {
                    json!(id)
                } else {
                    json!([id])
                },
            );
            assert!(matches!(
                execute_ingest_mutation("importMessage", &ctx, &args, None).await,
                Err(GmailCallError::InvalidArgument)
            ));
        }
    }
    for bytes in [b"invalid".to_vec(), vec![b'x'; 25 * 1024 * 1024 + 1]] {
        let args = json!({"filePath": "message.eml"})
            .as_object()
            .unwrap()
            .clone();
        assert!(matches!(
            execute_ingest_mutation("insertMessage", &ctx, &args, Some(&Reader(bytes))).await,
            Err(GmailCallError::InvalidArgument)
        ));
    }
}
#[test]
fn tier_and_catalog() {
    for mode in [
        GmailMode::Reader,
        GmailMode::Draft,
        GmailMode::Sender,
        GmailMode::Threads,
        GmailMode::MessageBox,
    ] {
        assert_eq!(
            mode_allows(mode, GmailOpKind::IngestMutation),
            mode == GmailMode::MessageBox
        );
    }
    assert_eq!(ingest_catalog_entries().len(), 2);
}
