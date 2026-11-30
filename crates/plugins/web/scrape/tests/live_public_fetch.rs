//! Opt-in readiness of the same single-hop public transport used by direct fetch.
//! The HTTPBingo test service documents its status route at https://httpbingo.org/.

use std::time::Duration;

use bytes::Bytes;
use http::{Method, Request, StatusCode};
use noko_plugin_web_core::transport::send_public;
use url::Url;

const ENDPOINT: &str = "https://httpbingo.org/status/204";

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_WEB_FETCH=1"]
async fn live_public_fetch_no_content() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_WEB_FETCH").as_deref() == Ok("1"),
        "live public Web fetch test requires NOKO_TEST_LIVE_WEB_FETCH=1"
    );

    let endpoint =
        Url::parse(ENDPOINT).unwrap_or_else(|_| panic!("invalid fixed public Web fetch endpoint"));
    let request = Request::builder()
        .method(Method::GET)
        .body(Bytes::new())
        .unwrap_or_else(|_| panic!("invalid live public Web fetch request"));
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send_public(&endpoint, request, 1024),
    )
    .await
    .unwrap_or_else(|_| panic!("live public Web fetch request timed out"))
    .unwrap_or_else(|_| panic!("live public Web fetch request failed"));

    assert!(
        response.status() == StatusCode::NO_CONTENT,
        "live public Web fetch returned HTTP {}",
        response.status().as_u16()
    );
    assert!(
        response.body().is_empty(),
        "live public Web fetch returned an unexpected body"
    );
}
