//! Explicitly enabled read-only readiness for a dedicated Threads test profile.

use std::{collections::BTreeMap, time::Duration};

use noko_plugin_thread_core::transport::{Error, Transport};
use noko_plugin_thread_read::request_for;
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
struct ProfileIdentifier {
    id: String,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_THREAD=1 and a dedicated Threads test profile access token"]
async fn live_thread_profile_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_THREAD").as_deref() == Ok("1"),
        "live Threads test requires NOKO_TEST_LIVE_THREAD=1"
    );
    let token = std::env::var("NOKO_TEST_THREAD_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Threads test requires NOKO_TEST_THREAD_ACCESS_TOKEN"));
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_THREAD_ACCESS_TOKEN must contain a nonempty access token"
    );

    let options = BTreeMap::from([("fields".into(), "id".into())]);
    let request = request_for("me", &options, &token)
        .unwrap_or_else(|_| panic!("live Threads profile request could not be constructed"));
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let transport = Transport::default();
    let result = tokio::time::timeout(Duration::from_secs(15), transport.execute(request, &cancel))
        .await
        .unwrap_or_else(|_| panic!("live Threads profile read timed out"));
    let body = match result {
        Ok(body) => body,
        Err(Error::Response(status)) => {
            panic!("live Threads profile returned HTTP {}", status.as_u16())
        }
        Err(_) => panic!("live Threads profile read could not be verified"),
    };
    let profile: ProfileIdentifier = serde_json::from_slice(&body)
        .unwrap_or_else(|_| panic!("live Threads returned an unexpected profile envelope"));
    assert!(
        !profile.id.is_empty() && profile.id.bytes().all(|byte| byte.is_ascii_digit()),
        "live Threads returned an unexpected profile identifier"
    );
}
