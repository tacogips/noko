//! Synthetic loopback contracts for supported Marketing read requests.
use super::{
    AdMobCollection, AdSenseCollection, LOOPBACK_ADDR, ReadOperation, build_request, send,
};
use noko_plugin_gmarketing_core::http::single_shot_client;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

async fn check(
    operation: ReadOperation<'_>,
    origin: &str,
    verb: &str,
    target: &str,
    expected_body: Option<Value>,
) {
    let server = MockServer::start().await;
    let request = build_request(
        operation.clone(),
        "invented-bearer",
        Some("invented-developer"),
    )
    .unwrap();
    assert!(request.uri().to_string().starts_with(origin));
    assert_eq!(request.uri().path_and_query().unwrap().as_str(), target);
    assert_eq!(request.headers()["authorization"], "Bearer invented-bearer");
    if origin.contains("googleads") {
        assert_eq!(request.headers()["developer-token"], "invented-developer");
    } else {
        assert!(!request.headers().contains_key("developer-token"));
    }
    if let Some(ref body) = expected_body {
        assert_eq!(
            serde_json::from_slice::<Value>(request.body()).unwrap(),
            *body
        );
        assert_eq!(request.headers()["content-type"], "application/json");
    } else {
        assert!(request.body().is_empty());
    }
    let mut mock = Mock::given(method(verb))
        .and(path(request.uri().path()))
        .and(header("authorization", "Bearer invented-bearer"));
    if origin.contains("googleads") {
        mock = mock.and(header("developer-token", "invented-developer"));
    }
    mock.respond_with(ResponseTemplate::new(200).set_body_json(json!({"synthetic": [1, 2]})))
        .expect(1)
        .mount(&server)
        .await;
    let response = LOOPBACK_ADDR
        .scope(
            *server.address(),
            send(
                &single_shot_client(),
                operation,
                "invented-bearer",
                Some("invented-developer"),
                &CancellationToken::new(),
            ),
        )
        .await
        .unwrap();
    assert!(response.status.is_success());
    assert_eq!(
        serde_json::from_slice::<Value>(&response.body).unwrap(),
        json!({"synthetic": [1, 2]})
    );
    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 1);
    assert_eq!(received[0].url[url::Position::BeforePath..], *target);
    if !origin.contains("googleads") {
        assert!(!received[0].headers.contains_key("developer-token"));
    }
    if let Some(body) = expected_body {
        assert_eq!(
            serde_json::from_slice::<Value>(&received[0].body).unwrap(),
            body
        );
    } else {
        assert!(received[0].body.is_empty());
    }
}

#[tokio::test]
async fn ads_reads_send_bearer_developer_and_encoded_bodies() {
    check(
        ReadOperation::AdsAccessibleCustomers,
        "https://googleads.googleapis.com",
        "GET",
        "/v25/customers:listAccessibleCustomers",
        None,
    )
    .await;
    let query = "SELECT campaign.id FROM campaign WHERE campaign.name = 'kite & sail'";
    check(
        ReadOperation::AdsSearch {
            customer: "123",
            query,
        },
        "https://googleads.googleapis.com",
        "POST",
        "/v25/customers/123/googleAds:search",
        Some(json!({"query":query})),
    )
    .await;
    check(
        ReadOperation::AdsAgency { customer: "123" },
        "https://googleads.googleapis.com",
        "POST",
        "/v25/customers/123/googleAds:search",
        Some(json!({"query":"SELECT customer_client.id, customer_client.descriptive_name, customer_client.manager, customer_client.level FROM customer_client WHERE customer_client.level <= 1"})),
    )
    .await;
    let body = json!({"keywordSeed":{"keywords":["paper kite & sail"]}});
    check(
        ReadOperation::AdsKeywordIdeas {
            customer: "123",
            body: body.clone(),
        },
        "https://googleads.googleapis.com",
        "POST",
        "/v25/customers/123:generateKeywordIdeas",
        Some(body),
    )
    .await;
}

#[tokio::test]
async fn other_supported_reads_encode_paths_queries_and_bodies() {
    let query = vec![
        ("metrics".into(), "PAGE_VIEWS".into()),
        ("filter".into(), "name==kite & sail".into()),
    ];
    check(
        ReadOperation::AdSenseReport {
            account: "pub-123",
            query: &query,
        },
        "https://adsense.googleapis.com",
        "GET",
        "/v2/accounts/pub-123/reports:generate?metrics=PAGE_VIEWS&filter=name%3D%3Dkite+%26+sail",
        None,
    )
    .await;
    check(
        ReadOperation::AdSenseList {
            account: "pub-123",
            collection: AdSenseCollection::Sites,
        },
        "https://adsense.googleapis.com",
        "GET",
        "/v2/accounts/pub-123/sites",
        None,
    )
    .await;
    check(
        ReadOperation::AdMobList {
            account: "pub-123",
            collection: AdMobCollection::Apps,
            beta: true,
        },
        "https://admob.googleapis.com",
        "GET",
        "/v1beta/accounts/pub-123/apps",
        None,
    )
    .await;
    let body = json!({"reportSpec":{"dateRange":{"startDate":{"year":2024,"month":1,"day":1}}}});
    check(
        ReadOperation::AdMobNetworkReport {
            account: "pub-123",
            body: body.clone(),
        },
        "https://admob.googleapis.com",
        "POST",
        "/v1/accounts/pub-123/networkReport:generate",
        Some(body),
    )
    .await;
    let body = json!({"startDate":"2024-01-01", "endDate":"2024-01-02", "dimensions":["query"]});
    check(
        ReadOperation::SearchConsoleSearchAnalytics {
            site: "https://example.test/kite & sail/",
            body: body.clone(),
        },
        "https://www.googleapis.com",
        "POST",
        "/webmasters/v3/sites/https:%2F%2Fexample.test%2Fkite%20&%20sail%2F/searchAnalytics/query",
        Some(body),
    )
    .await;
    let body =
        json!({"inspectionUrl":"https://example.test/kite", "siteUrl":"https://example.test/"});
    check(
        ReadOperation::SearchConsoleInspect { body: body.clone() },
        "https://searchconsole.googleapis.com",
        "POST",
        "/v1/urlInspection/index:inspect",
        Some(body),
    )
    .await;
}

#[tokio::test]
async fn account_and_collection_reads_use_their_exact_routes() {
    const ADSENSE: &str = "https://adsense.googleapis.com";
    const ADMOB: &str = "https://admob.googleapis.com";
    check(
        ReadOperation::AdSenseAccounts,
        ADSENSE,
        "GET",
        "/v2/accounts",
        None,
    )
    .await;
    check(
        ReadOperation::AdMobAccounts,
        ADMOB,
        "GET",
        "/v1/accounts",
        None,
    )
    .await;
    check(
        ReadOperation::SearchConsoleSites,
        "https://www.googleapis.com",
        "GET",
        "/webmasters/v3/sites",
        None,
    )
    .await;

    for (collection, name) in [
        (AdSenseCollection::AdClients, "adclients"),
        (AdSenseCollection::Payments, "payments"),
        (AdSenseCollection::PolicyIssues, "policyIssues"),
    ] {
        check(
            ReadOperation::AdSenseList {
                account: "pub-123",
                collection,
            },
            ADSENSE,
            "GET",
            &format!("/v2/accounts/pub-123/{name}"),
            None,
        )
        .await;
    }
    for (collection, name) in [
        (AdMobCollection::Apps, "apps"),
        (AdMobCollection::AdUnits, "adUnits"),
        (AdMobCollection::MediationGroups, "mediationGroups"),
        (AdMobCollection::AdSources, "adSources"),
    ] {
        for (beta, version) in [(false, "v1"), (true, "v1beta")] {
            check(
                ReadOperation::AdMobList {
                    account: "pub-123",
                    collection,
                    beta,
                },
                ADMOB,
                "GET",
                &format!("/{version}/accounts/pub-123/{name}"),
                None,
            )
            .await;
        }
    }
}

#[tokio::test]
async fn analytics_reports_and_admob_report_versions_preserve_the_request_body() {
    let body = json!({"metrics":[{"name":"activeUsers"}]});
    for (operation, action) in [
        (
            ReadOperation::AnalyticsRunReport {
                property: "123",
                body: body.clone(),
            },
            "runReport",
        ),
        (
            ReadOperation::AnalyticsCheckCompatibility {
                property: "123",
                body: body.clone(),
            },
            "checkCompatibility",
        ),
    ] {
        check(
            operation,
            "https://analyticsdata.googleapis.com",
            "POST",
            &format!("/v1beta/properties/123:{action}"),
            Some(body.clone()),
        )
        .await;
    }

    let body = json!({"reportSpec":{"metrics":["IMPRESSIONS"]}});
    for (operation, target) in [
        (
            ReadOperation::AdMobBetaNetworkReport {
                account: "pub-123",
                body: body.clone(),
            },
            "/v1beta/accounts/pub-123/networkReport:generate",
        ),
        (
            ReadOperation::AdMobMediationReport {
                account: "pub-123",
                body: body.clone(),
                beta: false,
            },
            "/v1/accounts/pub-123/mediationReport:generate",
        ),
        (
            ReadOperation::AdMobMediationReport {
                account: "pub-123",
                body: body.clone(),
                beta: true,
            },
            "/v1beta/accounts/pub-123/mediationReport:generate",
        ),
    ] {
        check(
            operation,
            "https://admob.googleapis.com",
            "POST",
            target,
            Some(body.clone()),
        )
        .await;
    }
}
