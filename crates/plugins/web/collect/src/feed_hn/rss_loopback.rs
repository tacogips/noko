//! RSS and Atom collector contracts over synthetic loopback HTTP.

use std::time::Duration;

use bytes::Bytes;
use http::{Request, Response};
use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
use serde_json::json;
use url::{Position, Url};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

use super::{CollectConfig, CollectionLimits, collect_feed_with};

const HOST: &str = "syndication.example.test";
const FEED: &str =
    "https://syndication.example.test/journal/feed.xml?channel=kite%2Batlas%2F%26&limit=2";
const ARTICLE: &str = "https://syndication.example.test/journal/entries/kite";
const RSS: &str = r#"<?xml version="1.0"?>
<rss version="2.0"><channel><title>Invented Journal</title><item>
<title>Invented Kite &amp; Atlas</title><link>entries/kite</link>
<pubDate>Wed, 03 Jan 2024 10:00:00 +0000</pubDate>
</item></channel></rss>"#;
const ATOM: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom"><title>Invented Journal</title><entry>
<title>Invented Kite &amp; Atlas</title><link rel="alternate" href="entries/kite"/>
<updated>2024-01-03T10:00:00Z</updated>
</entry></feed>"#;

fn config(fetch_articles: bool) -> CollectConfig {
    CollectConfig {
        options: json!({
            "url": FEED,
            "start": "2024-01-03T00:00:00Z",
            "end": "2024-01-04T00:00:00Z",
            "maximumItems": 1,
            "max_response_bytes": 4096,
            "blockedHosts": ["unrelated.invalid"],
            "fetchArticles": fetch_articles,
        }),
        context: json!({"fixture":"invented"}),
        action: crate::Action::Collect,
    }
}

async fn collect_fixture(
    server: &MockServer,
    fetch_articles: bool,
) -> Result<serde_json::Value, String> {
    async fn fetch(
        loopback_origin: &str,
        source: String,
        blocked_hosts: Vec<String>,
        bounds: CollectionLimits,
    ) -> Result<Response<Vec<u8>>, String> {
        assert!(matches!(source.as_str(), FEED | ARTICLE));
        let url = Url::parse(&source).expect("fixture upstream URL");
        assert_eq!(url.scheme(), "https");
        assert_eq!(url.host_str(), Some(HOST));
        assert_eq!(blocked_hosts, ["unrelated.invalid"]);
        assert_eq!(bounds.response_bytes, 4096);
        let target = &url[Position::BeforePath..Position::AfterQuery];
        let loopback =
            Url::parse(&format!("{loopback_origin}{target}")).expect("fixture loopback URL");
        assert_eq!(loopback.host_str(), Some("127.0.0.1"));
        let request = Request::get(target)
            .body(Bytes::new())
            .expect("fixture GET");
        tokio::time::timeout(
            Duration::from_secs(5),
            send_standalone(
                &loopback,
                request,
                bounds.response_bytes,
                ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            ),
        )
        .await
        .expect("fixture GET timed out")
        .map_err(|_| "fixture transport failed".to_owned())
    }

    let origin = server.uri();
    collect_feed_with(&config(fetch_articles), |source, hosts, bounds| {
        fetch(&origin, source, hosts, bounds)
    })
    .await
}

async fn expect_feed(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path("/journal/feed.xml"))
        .and(query_param("channel", "kite+atlas/&"))
        .and(query_param("limit", "2"))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

async fn assert_wire_requests(server: &MockServer, count: usize) {
    server.verify().await;
    let requests = server
        .received_requests()
        .await
        .expect("fixture request log");
    assert_eq!(requests.len(), count);
    assert_eq!(
        requests[0].url.query(),
        Some("channel=kite%2Batlas%2F%26&limit=2")
    );
    for request in &requests {
        assert!(request.body.is_empty());
        assert!(!request.headers.contains_key("authorization"));
        assert!(!request.headers.contains_key("cookie"));
    }
    if count == 2 {
        assert_eq!(requests[1].url.path(), "/journal/entries/kite");
        assert!(requests[1].url.query().is_none());
    }
}

#[tokio::test]
async fn rss_and_atom_feed_only_collectors_make_one_credential_free_request() {
    for (mime, xml) in [("application/rss+xml", RSS), ("application/atom+xml", ATOM)] {
        let server = MockServer::start().await;
        expect_feed(&server, ResponseTemplate::new(200).set_body_raw(xml, mime)).await;
        let result = collect_fixture(&server, false)
            .await
            .expect("collect fixture feed");

        let records = result["records"].as_array().expect("fixture records");
        assert_eq!(records.len(), 1);
        assert_eq!(records[0]["url"], ARTICLE);
        assert_eq!(records[0]["title"], "Invented Kite & Atlas");
        assert_eq!(records[0]["published_at"], "2024-01-03T10:00:00+00:00");
        assert_eq!(records[0]["text"], "");
        assert_eq!(records[0]["content_scope"], "feed-excerpt");
        assert_wire_requests(&server, 1).await;
    }
}

#[tokio::test]
async fn feed_failure_is_static_and_never_requests_linked_articles() {
    for (response, expected) in [
        (
            ResponseTemplate::new(503).set_body_string("invented provider detail"),
            "feed request failed",
        ),
        (
            ResponseTemplate::new(200).set_body_bytes([0xff]),
            "invalid feed encoding",
        ),
        (
            ResponseTemplate::new(200).set_body_string("<feed><entry>"),
            "invalid feed",
        ),
    ] {
        let server = MockServer::start().await;
        expect_feed(&server, response).await;

        assert_eq!(
            collect_fixture(&server, true).await,
            Err(expected.to_owned())
        );
        assert_wire_requests(&server, 1).await;
    }
}

#[tokio::test]
async fn enabling_articles_preserves_feed_then_single_selected_article_get() {
    let server = MockServer::start().await;
    expect_feed(
        &server,
        ResponseTemplate::new(200).set_body_raw(ATOM, "application/atom+xml"),
    )
    .await;
    Mock::given(method("GET"))
        .and(path("/journal/entries/kite"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            "<article><p>Invented kite article.</p></article>",
            "text/html",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let result = collect_fixture(&server, true)
        .await
        .expect("collect fixture article");

    assert_eq!(result["records"][0]["text"], "Invented kite article.");
    assert_eq!(result["records"][0]["content_scope"], "article");
    assert_wire_requests(&server, 2).await;
}
