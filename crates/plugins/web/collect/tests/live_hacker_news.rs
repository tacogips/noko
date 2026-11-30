//! Explicitly gated, read-only check of the official Hacker News ranking endpoint.

use std::time::Duration;

use bytes::Bytes;
use http::Request;
use noko_plugin_web_collect::feed_hn::HN_TOP_STORIES_URL;
use noko_plugin_web_core::transport::send_public;

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_HN=1"]
async fn live_hacker_news_ranking_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_HN").as_deref() == Ok("1"),
        "live Hacker News test requires NOKO_TEST_LIVE_HN=1"
    );

    let endpoint = url::Url::parse(HN_TOP_STORIES_URL)
        .unwrap_or_else(|_| panic!("invalid fixed Hacker News test endpoint"));
    let request = Request::get(endpoint.path())
        .body(Bytes::new())
        .unwrap_or_else(|_| panic!("could not construct Hacker News smoke request"));
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send_public(&endpoint, request, 64 * 1024),
    )
    .await
    .unwrap_or_else(|_| panic!("Hacker News ranking request timed out"))
    .unwrap_or_else(|_| panic!("Hacker News ranking request failed"));

    assert!(
        response.status().is_success(),
        "Hacker News ranking returned HTTP {}",
        response.status().as_u16()
    );
    assert!(
        serde_json::from_slice::<Vec<u64>>(response.body())
            .is_ok_and(|ids| ids.len() <= 500 && ids.iter().all(|id| *id > 0)),
        "Hacker News ranking response has an invalid shape"
    );
}
