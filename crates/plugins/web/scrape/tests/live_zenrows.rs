//! Explicitly enabled ZenRows account readiness using the subscription-details API.

use std::time::Duration;

use bytes::Bytes;
use http::{HeaderValue, Request};
use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
use serde::Deserialize;
use url::Url;
use zeroize::Zeroizing;

const SUBSCRIPTION_URL: &str = "https://api.zenrows.com/v1/subscriptions/self/details";

#[derive(Deserialize)]
struct Subscription {
    status: String,
    #[serde(rename = "usage_credits")]
    _usage_credits: u64,
    #[serde(rename = "credit_limit")]
    _credit_limit: u64,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_ZENROWS=1 and a dedicated ZenRows test-account key"]
async fn live_zenrows_subscription_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_ZENROWS").as_deref() == Ok("1"),
        "live ZenRows test requires NOKO_TEST_LIVE_ZENROWS=1"
    );
    let key = std::env::var("NOKO_TEST_ZENROWS_API_KEY")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live ZenRows test requires NOKO_TEST_ZENROWS_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_ZENROWS_API_KEY must contain a nonempty API key"
    );

    let endpoint = Url::parse(SUBSCRIPTION_URL)
        .unwrap_or_else(|_| panic!("invalid fixed ZenRows readiness endpoint"));
    let mut header = HeaderValue::from_str(&key)
        .unwrap_or_else(|_| panic!("live ZenRows credential is invalid"));
    header.set_sensitive(true);
    let mut request = Request::new(Bytes::new());
    request.headers_mut().insert("x-api-key", header);
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send_standalone(
            &endpoint,
            request,
            16 * 1024,
            ExecContext::StandaloneCli {
                allow_private: false,
            },
            false,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live ZenRows subscription request timed out"))
    .unwrap_or_else(|_| panic!("live ZenRows subscription request failed"));

    assert!(
        response.status().is_success(),
        "live ZenRows subscription returned HTTP {}",
        response.status().as_u16()
    );
    let subscription: Subscription = serde_json::from_slice(response.body())
        .unwrap_or_else(|_| panic!("live ZenRows subscription has an unexpected shape"));
    assert!(
        !subscription.status.trim().is_empty(),
        "live ZenRows subscription has an unexpected shape"
    );
}
