//! Hacker News collector contract against invented localhost responses.

use std::time::Duration;

use bytes::Bytes;
use http::{Request, Response};
use noko_plugin_web_core::{ssrf::ExecContext, transport::send_standalone};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

use super::{CollectConfig, CollectionLimits, collect_hacker_news_with, json};

const FIRST_ID: u64 = 9_999_010_103;
const FAILED_ID: u64 = 9_999_010_101;
const LAST_ID: u64 = 9_999_010_102;
const OUTSIDE_LIMIT: u64 = 9_999_010_104;

fn config() -> CollectConfig {
    CollectConfig {
        options: json!({
            "start": "2024-01-03T00:00:00Z",
            "end": "2024-01-04T00:00:00Z",
            "maximumItems": 4,
            "max_response_bytes": 4096,
            "fetchArticles": false
        }),
        context: json!({"fixture": "invented"}),
        action: crate::Action::Collect,
    }
}

async fn fetch_loopback(
    mock_url: &str,
    source: String,
    blocked_hosts: Vec<String>,
    limits: CollectionLimits,
) -> Result<Response<Vec<u8>>, String> {
    let upstream = url::Url::parse(&source).expect("valid collector URL");
    assert_eq!(upstream.scheme(), "https");
    match upstream.host_str() {
        Some("hacker-news.firebaseio.com") => assert!(upstream.query().is_none()),
        Some("hn.algolia.com") => {
            assert_eq!(upstream.path(), "/api/v1/search");
            assert_eq!(upstream.query_pairs().count(), 5);
        }
        _ => panic!("unexpected collector origin"),
    }
    assert_eq!(upstream.port(), None);
    assert!(upstream.username().is_empty() && upstream.password().is_none());
    assert!(upstream.fragment().is_none());
    assert!(blocked_hosts.is_empty());
    assert_eq!(limits.response_bytes, 4096);

    // Preserve the complete expected resource when retargeting to the fixture origin.
    let target = &upstream[url::Position::BeforePath..url::Position::AfterQuery];
    let loopback =
        url::Url::parse(&format!("{mock_url}{target}")).expect("valid localhost fixture URL");
    assert_eq!(loopback.host_str(), Some("127.0.0.1"));
    let request = Request::get(target)
        .body(Bytes::new())
        .expect("valid fixture request");
    tokio::time::timeout(
        Duration::from_secs(5),
        send_standalone(
            &loopback,
            request,
            limits.response_bytes,
            ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
        ),
    )
    .await
    .expect("fixture request timed out")
    .map_err(|_| "fixture transport failed".to_owned())
}

fn story_path(id: u64) -> String {
    format!("/v0/item/{id}.json")
}

#[tokio::test]
async fn current_ranking_uses_one_request_per_unique_candidate_and_reports_partial_failure() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v0/topstories.json"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([
            FIRST_ID,
            FAILED_ID,
            FIRST_ID,
            LAST_ID,
            OUTSIDE_LIMIT
        ])))
        .expect(1)
        .mount(&server)
        .await;
    for (id, title, score, text) in [
        (
            FIRST_ID,
            "Invented top-ranked story",
            57,
            "invented first excerpt",
        ),
        (
            LAST_ID,
            "Invented later story",
            34,
            "invented later excerpt",
        ),
    ] {
        Mock::given(method("GET"))
            .and(path(story_path(id)))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "id": id, "type": "story", "score": score, "time": 1704240300,
                "title": title, "text": text, "url": "https://articles.invalid/fixture"
            })))
            .expect(1)
            .mount(&server)
            .await;
    }
    Mock::given(method("GET"))
        .and(path(story_path(FAILED_ID)))
        .respond_with(ResponseTemplate::new(503).set_body_string("invented upstream error"))
        .expect(1)
        .mount(&server)
        .await;

    let mock_url = server.uri();
    let result = collect_hacker_news_with(&config(), |source, hosts, bounds| {
        fetch_loopback(&mock_url, source, hosts, bounds)
    })
    .await
    .expect("current ranking remains usable with one failed story");
    let records = result["records"].as_array().expect("story records");
    assert_eq!(records.len(), 2);
    assert_eq!(records[0]["identity"], FIRST_ID.to_string());
    assert_eq!(records[0]["title"], "Invented top-ranked story");
    assert_eq!(records[0]["text"], "invented first excerpt");
    assert_eq!(records[0]["url"], "https://articles.invalid/fixture");
    assert_eq!(records[0]["content_scope"], "title-and-excerpt");
    assert_eq!(records[1]["identity"], LAST_ID.to_string());
    assert_eq!(records[1]["title"], "Invented later story");
    assert_eq!(
        result["scan"],
        json!({"coverage":"current-top-listing-only", "unavailable":1})
    );
    assert_eq!(result["has_progress"], true);

    server.verify().await;
    let requests = server.received_requests().await.expect("fixture requests");
    let paths: Vec<_> = requests.iter().map(|request| request.url.path()).collect();
    assert_eq!(
        paths,
        [
            "/v0/topstories.json",
            &story_path(FIRST_ID),
            &story_path(FAILED_ID),
            &story_path(LAST_ID),
        ]
    );
}

#[tokio::test]
async fn ranking_failure_stops_before_sending_story_requests() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/v0/topstories.json"))
        .respond_with(ResponseTemplate::new(503).set_body_string("invented ranking diagnostic"))
        .expect(1)
        .mount(&server)
        .await;

    let mock_url = server.uri();
    let result = collect_hacker_news_with(&config(), |source, hosts, bounds| {
        fetch_loopback(&mock_url, source, hosts, bounds)
    })
    .await;
    assert_eq!(result, Err("ranking request failed".to_owned()));
    server.verify().await;
    assert_eq!(
        server
            .received_requests()
            .await
            .expect("fixture requests")
            .len(),
        1
    );
}

fn historical_config() -> CollectConfig {
    let mut config = config();
    config.options["historical"] = json!(true);
    config.options["start"] = json!("2024-01-03T00:00:00.250Z");
    config.options["end"] = json!("2024-01-04T00:00:00.500Z");
    config.options["minimumPoints"] = json!(23);
    config
}

async fn expect_algolia_search(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path("/api/v1/search"))
        .and(query_param("query", ""))
        .and(query_param("tags", "story"))
        .and(query_param(
            "numericFilters",
            "created_at_i>=1704240001,created_at_i<1704326401,points>=23",
        ))
        .and(query_param("hitsPerPage", "4"))
        .and(query_param("page", "0"))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn algolia_search_uses_bounded_filters_and_acquires_unique_synthetic_candidates() {
    let server = MockServer::start().await;
    expect_algolia_search(
        &server,
        ResponseTemplate::new(200).set_body_json(json!({
            "hits": [
                {"objectID": FIRST_ID.to_string(), "points": 89},
                {"objectID": FIRST_ID.to_string(), "points": 89},
                {"objectID": "fixture-wrong-id", "points": 49},
                {"objectID": LAST_ID.to_string(), "points": 38}
            ],
            "page": 0, "hitsPerPage": 4
        })),
    )
    .await;
    for (id, score) in [(FIRST_ID, 89), (LAST_ID, 38)] {
        Mock::given(method("GET"))
            .and(path(story_path(id)))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "id": id, "type": "story", "score": score, "time": 1704240300,
                "title": "Invented historical kite workshop",
                "url": "https://articles.invalid/kite-workshop"
            })))
            .expect(1)
            .mount(&server)
            .await;
    }
    let mock_url = server.uri();
    let result = collect_hacker_news_with(&historical_config(), |source, hosts, bounds| {
        fetch_loopback(&mock_url, source, hosts, bounds)
    })
    .await
    .expect("collect fixture historical ranking");

    assert_eq!(result["records"][0]["identity"], FIRST_ID.to_string());
    assert_eq!(result["records"][1]["identity"], LAST_ID.to_string());
    assert_eq!(
        result["scan"],
        json!({"coverage":"algolia-popularity-top-candidates", "unavailable":1})
    );
    server.verify().await;
    let requests = server.received_requests().await.expect("wire requests");
    let paths: Vec<_> = requests.iter().map(|request| request.url.path()).collect();
    assert_eq!(
        paths,
        [
            "/api/v1/search",
            &story_path(FIRST_ID),
            &story_path(LAST_ID)
        ]
    );
    assert!(requests[0].body.is_empty());
    assert!(!requests[0].headers.contains_key("authorization"));
    assert!(!requests[0].headers.contains_key("x-algolia-api-key"));
    assert!(!requests[0].headers.contains_key("cookie"));
}

#[tokio::test]
async fn algolia_search_failures_do_not_replay_or_fetch_firebase_items() {
    for response in [
        ResponseTemplate::new(429)
            .insert_header("retry-after", "0")
            .set_body_string("synthetic ranking diagnostic"),
        ResponseTemplate::new(307).insert_header("location", "/unexpected-follow"),
    ] {
        let server = MockServer::start().await;
        expect_algolia_search(&server, response).await;

        let mock_url = server.uri();
        let result = collect_hacker_news_with(&historical_config(), |source, hosts, bounds| {
            fetch_loopback(&mock_url, source, hosts, bounds)
        })
        .await;
        assert_eq!(result, Err("ranking request failed".to_owned()));
        server.verify().await;
        assert_eq!(
            server
                .received_requests()
                .await
                .expect("wire requests")
                .len(),
            1
        );
    }
}
