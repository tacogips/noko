//! Direct HTTP fetch and redirect policy over synthetic loopback responses.

use std::{error::Error, time::Duration};

use bytes::Bytes;
use http::{HeaderMap, HeaderName, HeaderValue, Request, Response, StatusCode};
use noko_plugin_web_core::{
    ssrf::ExecContext,
    transport::{send_public, send_standalone},
};
use tokio::{net::TcpListener, time::timeout};
use url::{Position, Url};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path, query_param},
};

use super::fetch_with_connector;

const ORIGIN: &str = "origin-fetch.example.test";
const DESTINATION: &str = "destination-fetch.example.test";
const LIMIT: usize = 1024;
const SENSITIVE_HEADERS: [(&str, &str); 5] = [
    ("authorization", "Bearer invented-kite-token"),
    ("proxy-authorization", "Basic invented-proxy-value"),
    ("cookie", "fixture_session=invented"),
    ("x-api-key", "invented-paper-key"),
    ("referer", "https://referrer-fetch.example.test/paper"),
];

async fn send_fixture(
    server: &MockServer,
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>> {
    assert_eq!(limit, LIMIT);
    let target = &url[Position::BeforePath..Position::AfterQuery];
    let loopback = Url::parse(&format!("{}{target}", server.uri())).unwrap();
    assert_eq!(loopback.host_str(), Some("127.0.0.1"));
    timeout(
        Duration::from_secs(5),
        send_standalone(
            &loopback,
            request,
            limit,
            ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
        ),
    )
    .await
    .expect("fixture HTTP request took too long")
}

#[tokio::test]
async fn follows_relative_and_cross_origin_hops_with_wire_header_policy() {
    let origin = MockServer::start().await;
    let destination = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/papers/start"))
        .and(query_param("page", "kite+sketch"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "../next"))
        .expect(1)
        .mount(&origin)
        .await;
    Mock::given(method("GET"))
        .and(path("/next"))
        .respond_with(ResponseTemplate::new(307).insert_header(
            "location",
            format!("https://{DESTINATION}/result?cursor=paper%2Fkite"),
        ))
        .expect(1)
        .mount(&origin)
        .await;
    Mock::given(method("GET"))
        .and(path("/result"))
        .and(query_param("cursor", "paper/kite"))
        .respond_with(ResponseTemplate::new(200).set_body_string("invented kite sketch"))
        .expect(1)
        .mount(&destination)
        .await;

    let mut headers = HeaderMap::new();
    for (name, value) in SENSITIVE_HEADERS {
        headers.insert(
            HeaderName::from_static(name),
            HeaderValue::from_static(value),
        );
    }
    headers.insert("accept", HeaderValue::from_static("text/plain"));
    headers.insert(
        "host",
        HeaderValue::from_static("custom-fetch.example.test"),
    );
    let url = Url::parse(&format!("https://{ORIGIN}/papers/start?page=kite%2Bsketch")).unwrap();
    let (response, final_url) =
        fetch_with_connector(url, headers, LIMIT, async |url, request, limit| {
            let server = match url.host_str() {
                Some(ORIGIN) => &origin,
                Some(DESTINATION) => &destination,
                _ => panic!("unexpected fixture authority"),
            };
            assert_eq!(url.scheme(), "https");
            send_fixture(server, url, request, limit).await
        })
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.body(), b"invented kite sketch");
    assert_eq!(
        final_url.as_str(),
        format!("https://{DESTINATION}/result?cursor=paper%2Fkite")
    );
    let origin_requests = origin.received_requests().await.unwrap();
    let [first, next] = origin_requests.as_slice() else {
        panic!("expected exactly two origin requests");
    };
    let destination_requests = destination.received_requests().await.unwrap();
    let [last] = destination_requests.as_slice() else {
        panic!("expected exactly one destination request");
    };

    for (name, value) in SENSITIVE_HEADERS {
        assert_eq!(first.headers.get(name).unwrap(), value);
        if name == "referer" {
            assert!(!next.headers.contains_key(name));
        } else {
            assert_eq!(next.headers.get(name).unwrap(), value);
        }
        assert!(!last.headers.contains_key(name));
    }
    assert_eq!(first.headers["host"], "custom-fetch.example.test");
    for (request, server) in [(next, &origin), (last, &destination)] {
        assert_eq!(
            request.headers["host"],
            server.uri().strip_prefix("http://").unwrap()
        );
    }
    for request in [first, next, last] {
        assert_eq!(request.headers["accept"], "text/plain");
        assert!(request.body.is_empty());
    }
}

#[tokio::test]
async fn returns_rate_limit_without_retry_and_rejects_an_oversized_body() {
    for (response, expected_status) in [
        (
            ResponseTemplate::new(429)
                .insert_header("retry-after", "0")
                .set_body_string("invented provider rate limit"),
            Some(StatusCode::TOO_MANY_REQUESTS),
        ),
        (
            ResponseTemplate::new(200).set_body_bytes(vec![b'k'; LIMIT + 1]),
            None,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/paper"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let url = Url::parse(&format!("https://{ORIGIN}/paper")).unwrap();
        let result =
            fetch_with_connector(url, HeaderMap::new(), LIMIT, async |url, request, limit| {
                assert_eq!(url.host_str(), Some(ORIGIN));
                send_fixture(&server, url, request, limit).await
            })
            .await;

        match expected_status {
            Some(status) => assert_eq!(result.unwrap().0.status(), status),
            None => assert_eq!(
                result.unwrap_err().to_string(),
                "response exceeds byte limit"
            ),
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn rejects_unsafe_redirects_before_dispatching_the_target() {
    for (location, expected) in [
        (format!("http://{DESTINATION}/paper"), "unsafe redirect"),
        (
            format!("https://invented@{DESTINATION}/paper"),
            "userinfo forbidden",
        ),
        ("file:///invented-paper".to_owned(), "unsafe redirect"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/paper"))
            .respond_with(ResponseTemplate::new(302).insert_header("location", location))
            .expect(1)
            .mount(&server)
            .await;
        let url = Url::parse(&format!("https://{ORIGIN}/paper")).unwrap();

        let result =
            fetch_with_connector(url, HeaderMap::new(), LIMIT, async |url, request, limit| {
                assert_eq!(url.host_str(), Some(ORIGIN));
                send_fixture(&server, url, request, limit).await
            })
            .await;

        assert_eq!(result.unwrap_err().to_string(), expected);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn rejects_redirect_to_private_address_at_the_next_transport_boundary() {
    let server = MockServer::start().await;
    let blocked = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = format!("https://{}/paper", blocked.local_addr().unwrap());
    Mock::given(method("GET"))
        .and(path("/paper"))
        .respond_with(ResponseTemplate::new(307).insert_header("location", target.as_str()))
        .expect(1)
        .mount(&server)
        .await;
    let url = Url::parse(&format!("https://{ORIGIN}/paper")).unwrap();

    let result = fetch_with_connector(url, HeaderMap::new(), LIMIT, async |url, request, limit| {
        if url.host_str() == Some(ORIGIN) {
            send_fixture(&server, url, request, limit).await
        } else {
            assert_eq!(url.as_str(), target);
            send_public(url, request, limit).await
        }
    })
    .await;

    assert_eq!(result.unwrap_err().to_string(), "non-public DNS response");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
    assert!(
        timeout(Duration::from_millis(30), blocked.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn stops_after_ten_followed_redirects() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/loop"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/loop"))
        .expect(11)
        .mount(&server)
        .await;
    let url = Url::parse(&format!("https://{ORIGIN}/loop")).unwrap();

    let result = fetch_with_connector(url, HeaderMap::new(), LIMIT, async |url, request, limit| {
        assert_eq!(url.host_str(), Some(ORIGIN));
        send_fixture(&server, url, request, limit).await
    })
    .await;

    assert_eq!(result.unwrap_err().to_string(), "redirect limit exceeded");
    assert_eq!(server.received_requests().await.unwrap().len(), 11);
}
