//! Explicitly gated, credential-free readiness for the Algolia Hacker News endpoint.

use std::time::Duration;

use bytes::Bytes;
use http::Request;
use noko_plugin_web_collect::feed_hn::HN_ALGOLIA_SEARCH_URL;
use noko_plugin_web_core::transport::send_public;
use serde::Deserialize;

#[derive(Deserialize)]
struct SearchResponse {
    hits: Vec<Hit>,
}

#[derive(Deserialize)]
struct Hit {
    #[serde(rename = "objectID")]
    id: String,
    points: i64,
}

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_HN_ALGOLIA=1"]
async fn live_hacker_news_algolia_search_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_HN_ALGOLIA").as_deref() == Ok("1"),
        "live Hacker News Algolia test requires NOKO_TEST_LIVE_HN_ALGOLIA=1"
    );

    let mut endpoint = url::Url::parse(HN_ALGOLIA_SEARCH_URL)
        .unwrap_or_else(|_| panic!("invalid fixed Hacker News Algolia endpoint"));
    endpoint
        .query_pairs_mut()
        .append_pair("query", "noko-synthetic-readiness-9e2b3cd15f")
        .append_pair("tags", "story")
        .append_pair("numericFilters", "points>=0")
        .append_pair("hitsPerPage", "1")
        .append_pair("page", "0");
    let request = Request::new(Bytes::new());
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send_public(&endpoint, request, 64 * 1024),
    )
    .await
    .unwrap_or_else(|_| panic!("Hacker News Algolia request timed out"))
    .unwrap_or_else(|_| panic!("Hacker News Algolia request failed"));

    assert!(
        response.status().is_success(),
        "Hacker News Algolia returned HTTP {}",
        response.status().as_u16()
    );
    assert!(
        serde_json::from_slice::<SearchResponse>(response.body()).is_ok_and(|result| {
            result.hits.len() <= 1
                && result
                    .hits
                    .iter()
                    .all(|hit| hit.id.parse::<u64>().is_ok_and(|id| id > 0) && hit.points >= 0)
        }),
        "Hacker News Algolia response has an invalid shape"
    );
}
