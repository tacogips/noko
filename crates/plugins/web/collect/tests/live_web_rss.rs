//! Explicitly enabled, read-only readiness for the Rust project's public Atom feed.

use std::time::Duration;

use bytes::Bytes;
use http::Request;
use noko_plugin_web_core::transport::send_public;
use noko_plugin_web_strategy::extract_feed;
use url::Url;

const RUST_BLOG_FEED: &str = "https://blog.rust-lang.org/feed.xml";

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_WEB_RSS=1"]
async fn live_web_rss_atom_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_WEB_RSS").as_deref() == Ok("1"),
        "live Web RSS test requires NOKO_TEST_LIVE_WEB_RSS=1"
    );
    let url = Url::parse(RUST_BLOG_FEED)
        .unwrap_or_else(|_| panic!("invalid fixed Web RSS feed endpoint"));
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        send_public(&url, Request::new(Bytes::new()), 2 * 1024 * 1024),
    )
    .await
    .unwrap_or_else(|_| panic!("live Web RSS feed request timed out"))
    .unwrap_or_else(|_| panic!("live Web RSS feed request failed"));

    assert!(
        response.status().is_success(),
        "live Web RSS feed returned HTTP {}",
        response.status().as_u16()
    );
    let xml = std::str::from_utf8(response.body())
        .unwrap_or_else(|_| panic!("live Web RSS feed has invalid encoding"));
    let feed = extract_feed(xml, RUST_BLOG_FEED, 1)
        .unwrap_or_else(|_| panic!("live Web RSS feed has invalid XML shape"));
    assert!(
        feed.first().is_some_and(|item| {
            item.published.is_some()
                && Url::parse(&item.url).is_ok_and(|url| {
                    url.scheme() == "https"
                        && url.host_str() == Some("blog.rust-lang.org")
                        && url.username().is_empty()
                        && url.password().is_none()
                })
        }),
        "live Web RSS feed returned an unexpected entry shape"
    );
}
