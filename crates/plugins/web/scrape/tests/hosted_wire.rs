//! Standalone provider request contracts over synthetic loopback HTTP.

use std::{io, time::Duration};

use noko_plugin_web_core::ssrf::ExecContext;
use noko_plugin_web_scrape::{Backend, HostedOptions, fetch_hosted_provider};
use serde_json::json;
use url::Url;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param},
};

const BACKENDS: [Backend; 3] = [Backend::Firecrawl, Backend::Zenrows, Backend::Kitesurf];
const CREDENTIAL: &str = "fixture-hosted+key/=";
const ACCOUNT: &str = "00000000000000000000000000000a42";
const TARGET: &str = "https://kite.example.test/draft?view=reader%2Bmode&limit=2";
const HTML: &str = "<article>Invented kite fixture.</article>";

async fn fetch_fixture(
    backend: Backend,
    server: &MockServer,
    response: ResponseTemplate,
) -> io::Result<String> {
    let mock = match backend {
        Backend::Firecrawl => Mock::given(method("POST"))
            .and(path("/v1/scrape"))
            .and(header("authorization", "Bearer fixture-hosted+key/="))
            .and(header("content-type", "application/json"))
            .and(body_json(json!({"url":TARGET, "formats":["html"]}))),
        Backend::Zenrows => Mock::given(method("GET"))
            .and(path("/v1/"))
            .and(query_param("apikey", CREDENTIAL))
            .and(query_param("url", TARGET))
            .and(query_param("js_render", "true")),
        Backend::Kitesurf => Mock::given(method("POST"))
            .and(path(format!(
                "/client/v4/accounts/{ACCOUNT}/browser-run/content"
            )))
            .and(query_param("browser", "kitesurf"))
            .and(header("authorization", "Bearer fixture-hosted+key/="))
            .and(header("content-type", "application/json"))
            .and(body_json(json!({"url":TARGET}))),
        _ => unreachable!("hosted fixture provider"),
    };
    mock.respond_with(response).expect(1).mount(server).await;

    let mut origin = Url::parse(&server.uri()).expect("fixture server URL");
    if backend == Backend::Kitesurf {
        origin.set_path("/client/v4");
    }
    let target = Url::parse(TARGET).expect("fixture target URL");
    let options = HostedOptions {
        backend,
        base_url: &origin,
        target: &target,
        api_key: CREDENTIAL,
        account_id: (backend == Backend::Kitesurf).then_some(ACCOUNT),
        render_js: true,
    };
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        fetch_hosted_provider(
            &options,
            ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
            4096,
        ),
    )
    .await
    .expect("hosted loopback request timed out");

    server.verify().await;
    let requests = server.received_requests().await.expect("fixture requests");
    let [request] = requests.as_slice() else {
        panic!("expected exactly one hosted request");
    };
    assert!(!request.headers.contains_key("cookie"));
    match backend {
        Backend::Firecrawl => assert!(request.url.query().is_none()),
        Backend::Zenrows => {
            assert!(request.body.is_empty());
            assert!(!request.headers.contains_key("authorization"));
            assert_eq!(request.url.query_pairs().count(), 3);
        }
        Backend::Kitesurf => assert_eq!(request.url.query(), Some("browser=kitesurf")),
        _ => unreachable!("hosted fixture provider"),
    }
    result
}

#[tokio::test]
async fn hosted_providers_use_their_exact_wire_contracts_and_decode_html() {
    for (backend, response) in [
        (
            Backend::Firecrawl,
            ResponseTemplate::new(200).set_body_json(json!({"success":true,"data":{"html":HTML}})),
        ),
        (
            Backend::Zenrows,
            ResponseTemplate::new(200).set_body_raw(HTML, "text/html"),
        ),
        (
            Backend::Kitesurf,
            ResponseTemplate::new(200).set_body_json(json!({"success":true,"result":HTML})),
        ),
    ] {
        let server = MockServer::start().await;
        assert_eq!(
            fetch_fixture(backend, &server, response).await.unwrap(),
            HTML
        );
    }
}

#[tokio::test]
async fn hosted_providers_refuse_redirects_without_credential_replay() {
    for backend in BACKENDS {
        let server = MockServer::start().await;
        let response = ResponseTemplate::new(307)
            .insert_header("location", format!("{}/unexpected-follow", server.uri()));
        let error = fetch_fixture(backend, &server, response).await.unwrap_err();
        assert_eq!(
            error.to_string(),
            "hosted scraper returned an unsuccessful response"
        );
    }
}

#[tokio::test]
async fn hosted_providers_report_rate_limit_without_retrying_or_echoing_provider_details() {
    for backend in BACKENDS {
        let server = MockServer::start().await;
        let response = ResponseTemplate::new(429)
            .insert_header("retry-after", "0")
            .set_body_json(
                json!({"error":"invented hosted quota message","diagnostic":CREDENTIAL}),
            );
        let error = fetch_fixture(backend, &server, response).await.unwrap_err();
        assert_eq!(
            error.to_string(),
            "hosted scraper returned an unsuccessful response"
        );
    }
}
