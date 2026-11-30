use std::time::Duration;

use noko_plugin_instagram_core::transport::LoginMode;
use noko_plugin_instagram_read::{ReadRequest, ReaderService};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[tokio::test]
#[ignore = "requires explicit live Instagram opt-in and an Instagram Login token"]
async fn live_instagram_me() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_INSTAGRAM").as_deref() == Ok("1"),
        "live Instagram test requires NOKO_TEST_LIVE_INSTAGRAM=1"
    );
    let token = std::env::var("NOKO_TEST_INSTAGRAM_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Instagram test requires NOKO_TEST_INSTAGRAM_ACCESS_TOKEN")
        });
    assert!(
        !token.trim().is_empty(),
        "live Instagram test requires NOKO_TEST_INSTAGRAM_ACCESS_TOKEN"
    );

    let request = ReadRequest {
        path: "me?fields=id".into(),
    };
    let cancel = CancellationToken::new();
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        ReaderService::execute(&request, LoginMode::Instagram, &token, &cancel),
    )
    .await;
    let Ok(Ok(response)) = result else {
        panic!("live Instagram identity request failed");
    };
    assert!(
        response
            .data
            .get("id")
            .and_then(Value::as_str)
            .is_some_and(|id| !id.is_empty()
                && id.len() <= 80
                && id.bytes().all(|b| b.is_ascii_digit())),
        "live Instagram identity response has an invalid shape"
    );
}
