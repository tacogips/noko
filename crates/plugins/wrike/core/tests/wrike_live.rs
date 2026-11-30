//! Explicitly enabled read-only readiness for a standard-region Wrike test account.

use std::time::Duration;

use noko_plugin_wrike_core::{Secret, transport::Transport};
use serde::{Deserialize, de::IgnoredAny};
use tokio_util::sync::CancellationToken;

#[derive(Deserialize)]
struct ContactEnvelope {
    kind: String,
    data: Vec<IgnoredAny>,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_WRIKE=1 and a dedicated standard-region access token"]
async fn live_wrike_contact_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_WRIKE").as_deref() == Ok("1"),
        "live Wrike test requires NOKO_TEST_LIVE_WRIKE=1"
    );
    let token = std::env::var("NOKO_TEST_WRIKE_ACCESS_TOKEN")
        .map(Secret::new)
        .unwrap_or_else(|_| panic!("live Wrike test requires NOKO_TEST_WRIKE_ACCESS_TOKEN"));
    assert!(
        !token.expose().is_empty() && token.expose().bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_WRIKE_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let transport = Transport::new();
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        transport.read_own_contact(&token, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live Wrike contact request timed out"))
    .unwrap_or_else(|_| panic!("live Wrike contact request could not be verified"));
    assert!(
        response.status.is_success(),
        "live Wrike contacts returned HTTP {}",
        response.status.as_u16()
    );
    let envelope: ContactEnvelope = serde_json::from_slice(&response.body)
        .unwrap_or_else(|_| panic!("live Wrike returned an unexpected contact envelope"));
    assert!(
        envelope.kind == "contacts" && envelope.data.len() == 1,
        "live Wrike returned an unexpected contact envelope"
    );
}
