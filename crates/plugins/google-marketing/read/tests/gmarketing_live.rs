//! Explicitly enabled readiness for universal Google Analytics metadata.

use std::time::Duration;

use noko_plugin_gmarketing_core::http::single_shot_client;
use noko_plugin_gmarketing_read::requests::{ReadOperation, send};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
struct Metadata {
    dimensions: Vec<Field>,
    metrics: Vec<Field>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Field {
    api_name: String,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GMARKETING=1 and a dedicated Analytics read-only access token"]
async fn live_gmarketing_analytics_metadata() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GMARKETING").as_deref() == Ok("1"),
        "live Google Marketing test requires NOKO_TEST_LIVE_GMARKETING=1"
    );
    let token = std::env::var("NOKO_TEST_GMARKETING_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Google Marketing test requires NOKO_TEST_GMARKETING_ACCESS_TOKEN")
        });
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GMARKETING_ACCESS_TOKEN must contain a nonempty bearer token"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let client = single_shot_client();
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send(
            &client,
            ReadOperation::AnalyticsMetadata { property: "0" },
            &token,
            None,
            &cancel,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Google Analytics metadata read timed out"))
    .unwrap_or_else(|_| panic!("live Google Analytics metadata read could not be verified"));
    assert!(
        response.status.is_success(),
        "live Google Analytics metadata returned HTTP {}",
        response.status.as_u16()
    );
    let metadata: Metadata = serde_json::from_slice(&response.body).unwrap_or_else(|_| {
        panic!("live Google Analytics returned an unexpected metadata envelope")
    });
    assert!(
        !metadata.dimensions.is_empty()
            && !metadata.metrics.is_empty()
            && metadata
                .dimensions
                .iter()
                .chain(&metadata.metrics)
                .all(|field| !field.api_name.is_empty()),
        "live Google Analytics returned an unexpected metadata envelope"
    );
}
