//! Read-only Google Marketing request construction.
use bytes::Bytes;
use http::{Method, Request};
use url::Url;

/// Supported read operations and resource identifiers.
#[cfg_attr(test, derive(Clone))]
pub enum ReadOperation<'a> {
    AdsAccessibleCustomers,
    AdsSearch {
        customer: &'a str,
        query: &'a str,
    },
    AdsAgency {
        customer: &'a str,
    },
    AdsKeywordIdeas {
        customer: &'a str,
        body: serde_json::Value,
    },
    AdSenseAccounts,
    AdSenseList {
        account: &'a str,
        collection: AdSenseCollection,
    },
    AdSenseReport {
        account: &'a str,
        query: &'a [(String, String)],
    },
    AdMobAccounts,
    AdMobList {
        account: &'a str,
        collection: AdMobCollection,
        beta: bool,
    },
    AdMobMediationReport {
        account: &'a str,
        body: serde_json::Value,
        beta: bool,
    },
    AdMobBetaNetworkReport {
        account: &'a str,
        body: serde_json::Value,
    },
    AdMobNetworkReport {
        account: &'a str,
        body: serde_json::Value,
    },
    AnalyticsMetadata {
        property: &'a str,
    },
    AnalyticsRunReport {
        property: &'a str,
        body: serde_json::Value,
    },
    AnalyticsCheckCompatibility {
        property: &'a str,
        body: serde_json::Value,
    },
    SearchConsoleSites,
    SearchConsoleSearchAnalytics {
        site: &'a str,
        body: serde_json::Value,
    },
    SearchConsoleInspect {
        body: serde_json::Value,
    },
}

/// Supported AdSense account collections.
#[derive(Clone, Copy)]
pub enum AdSenseCollection {
    AdClients,
    Sites,
    Payments,
    PolicyIssues,
}
impl AdSenseCollection {
    fn name(self) -> &'static str {
        match self {
            Self::AdClients => "adclients",
            Self::Sites => "sites",
            Self::Payments => "payments",
            Self::PolicyIssues => "policyIssues",
        }
    }
}
/// Supported AdMob account collections.
#[derive(Clone, Copy)]
pub enum AdMobCollection {
    Apps,
    AdUnits,
    MediationGroups,
    AdSources,
}
impl AdMobCollection {
    fn name(self) -> &'static str {
        match self {
            Self::Apps => "apps",
            Self::AdUnits => "adUnits",
            Self::MediationGroups => "mediationGroups",
            Self::AdSources => "adSources",
        }
    }
}

/// Invalid identifier or request construction failure.
#[derive(Debug, thiserror::Error)]
pub enum RequestError {
    #[error("invalid resource identifier")]
    InvalidIdentifier,
    #[error("unable to build read request")]
    Build,
}

/// Construct a read request using a fixed provider origin and escaped identifiers.
pub fn build_request(
    operation: ReadOperation<'_>,
    token: &str,
    developer_token: Option<&str>,
) -> Result<Request<Bytes>, RequestError> {
    let analytics_property;
    let ads_customer;
    let mut query_params: Option<&[(String, String)]> = None;
    let (base, pieces, body, ads): (&str, Vec<&str>, Option<serde_json::Value>, bool) =
        match operation {
            ReadOperation::AdsAccessibleCustomers => (
                "https://googleads.googleapis.com",
                vec!["v25", "customers:listAccessibleCustomers"],
                None,
                true,
            ),
            ReadOperation::AdsSearch { customer, query } => (
                "https://googleads.googleapis.com",
                vec!["v25", "customers", customer, "googleAds:search"],
                Some(serde_json::json!({"query":query})),
                true,
            ),
            ReadOperation::AdsAgency { customer } => (
                "https://googleads.googleapis.com",
                vec!["v25", "customers", customer, "googleAds:search"],
                Some(
                    serde_json::json!({"query":"SELECT customer_client.id, customer_client.descriptive_name, customer_client.manager, customer_client.level FROM customer_client WHERE customer_client.level <= 1"}),
                ),
                true,
            ),
            ReadOperation::AdsKeywordIdeas { customer, body } => {
                if customer.is_empty() || !customer.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(RequestError::InvalidIdentifier);
                }
                ads_customer = format!("{customer}:generateKeywordIdeas");
                (
                    "https://googleads.googleapis.com",
                    vec!["v25", "customers", &ads_customer],
                    Some(body),
                    true,
                )
            }
            ReadOperation::AdSenseAccounts => (
                "https://adsense.googleapis.com",
                vec!["v2", "accounts"],
                None,
                false,
            ),
            ReadOperation::AdSenseList {
                account,
                collection,
            } => (
                "https://adsense.googleapis.com",
                vec!["v2", "accounts", account, collection.name()],
                None,
                false,
            ),
            ReadOperation::AdSenseReport { account, query } => {
                query_params = Some(query);
                (
                    "https://adsense.googleapis.com",
                    vec!["v2", "accounts", account, "reports:generate"],
                    None,
                    false,
                )
            }
            ReadOperation::AdMobAccounts => (
                "https://admob.googleapis.com",
                vec!["v1", "accounts"],
                None,
                false,
            ),
            ReadOperation::AdMobList {
                account,
                collection,
                beta,
            } => (
                "https://admob.googleapis.com",
                vec![
                    if beta { "v1beta" } else { "v1" },
                    "accounts",
                    account,
                    collection.name(),
                ],
                None,
                false,
            ),
            ReadOperation::AdMobMediationReport {
                account,
                body,
                beta,
            } => (
                "https://admob.googleapis.com",
                vec![
                    if beta { "v1beta" } else { "v1" },
                    "accounts",
                    account,
                    "mediationReport:generate",
                ],
                Some(body),
                false,
            ),
            ReadOperation::AdMobBetaNetworkReport { account, body } => (
                "https://admob.googleapis.com",
                vec!["v1beta", "accounts", account, "networkReport:generate"],
                Some(body),
                false,
            ),
            ReadOperation::AdMobNetworkReport { account, body } => (
                "https://admob.googleapis.com",
                vec!["v1", "accounts", account, "networkReport:generate"],
                Some(body),
                false,
            ),
            ReadOperation::AnalyticsMetadata { property } => (
                "https://analyticsdata.googleapis.com",
                vec!["v1beta", "properties", property, "metadata"],
                None,
                false,
            ),
            ReadOperation::AnalyticsRunReport { property, body } => {
                if property.is_empty() {
                    return Err(RequestError::InvalidIdentifier);
                }
                analytics_property = format!("{property}:runReport");
                (
                    "https://analyticsdata.googleapis.com",
                    vec!["v1beta", "properties", &analytics_property],
                    Some(body),
                    false,
                )
            }
            ReadOperation::AnalyticsCheckCompatibility { property, body } => {
                if property.is_empty() {
                    return Err(RequestError::InvalidIdentifier);
                }
                analytics_property = format!("{property}:checkCompatibility");
                (
                    "https://analyticsdata.googleapis.com",
                    vec!["v1beta", "properties", &analytics_property],
                    Some(body),
                    false,
                )
            }
            ReadOperation::SearchConsoleSites => (
                "https://www.googleapis.com",
                vec!["webmasters", "v3", "sites"],
                None,
                false,
            ),
            ReadOperation::SearchConsoleSearchAnalytics { site, body } => (
                "https://www.googleapis.com",
                vec![
                    "webmasters",
                    "v3",
                    "sites",
                    site,
                    "searchAnalytics",
                    "query",
                ],
                Some(body),
                false,
            ),
            ReadOperation::SearchConsoleInspect { body } => (
                "https://searchconsole.googleapis.com",
                vec!["v1", "urlInspection", "index:inspect"],
                Some(body),
                false,
            ),
        };
    if token.is_empty()
        || pieces
            .iter()
            .any(|p| p.is_empty() || *p == "." || *p == "..")
    {
        return Err(RequestError::InvalidIdentifier);
    }
    let mut url = Url::parse(base).map_err(|_| RequestError::Build)?;
    {
        let mut segments = url.path_segments_mut().map_err(|_| RequestError::Build)?;
        segments.clear();
        for piece in pieces {
            segments.push(piece);
        }
    }
    if let Some(query) = query_params {
        let mut pairs = url.query_pairs_mut();
        for (key, value) in query {
            pairs.append_pair(key, value);
        }
    }
    let method = if body.is_some() {
        Method::POST
    } else {
        Method::GET
    };
    let mut builder = Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"));
    if ads {
        builder = builder.header(
            "developer-token",
            developer_token
                .filter(|v| !v.is_empty())
                .ok_or(RequestError::InvalidIdentifier)?,
        );
    }
    let payload = match body {
        Some(mut value) => {
            builder = builder.header(http::header::CONTENT_TYPE, "application/json");
            value.sort_all_objects();
            serde_json::to_vec(&value).map_err(|_| RequestError::Build)?
        }
        None => Vec::new(),
    };
    builder
        .body(Bytes::from(payload))
        .map_err(|_| RequestError::Build)
}

/// Failure in read request construction or dispatch.
#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    #[error(transparent)]
    Request(#[from] RequestError),
    #[error(transparent)]
    Transport(#[from] noko_httpx::HttpxError),
}

/// Construct and send one supported read operation without retries.
pub async fn send(
    client: &dyn noko_httpx::HttpDoer,
    operation: ReadOperation<'_>,
    token: &str,
    developer_token: Option<&str>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<noko_plugin_gmarketing_core::http::Response, ReadError> {
    let request = build_request(operation, token, developer_token)?;
    #[cfg(test)]
    let request = retarget_loopback(request)?;
    Ok(
        noko_plugin_gmarketing_core::http::execute(client, request, cancel, 8 * 1024 * 1024)
            .await?,
    )
}

#[cfg(test)]
tokio::task_local! {
    static LOOPBACK_ADDR: std::net::SocketAddr;
}

#[cfg(test)]
fn retarget_loopback(mut request: Request<Bytes>) -> Result<Request<Bytes>, RequestError> {
    if let Ok(addr) = LOOPBACK_ADDR.try_with(|addr| *addr) {
        if !addr.ip().is_loopback() {
            return Err(RequestError::Build);
        }
        let path = request.uri().path_and_query().ok_or(RequestError::Build)?;
        *request.uri_mut() = format!("http://{addr}{path}")
            .parse()
            .map_err(|_| RequestError::Build)?;
    }
    Ok(request)
}

#[cfg(test)]
#[path = "marketing_wire_tests.rs"]
mod marketing_wire_tests;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sites_are_escaped_and_requests_are_read_only() {
        let request = build_request(
            ReadOperation::SearchConsoleSearchAnalytics {
                site: "https://example.test/",
                body: serde_json::json!({}),
            },
            "token",
            None,
        )
        .unwrap();
        assert_eq!(request.method(), Method::POST);
        assert!(
            request
                .uri()
                .to_string()
                .contains("https:%2F%2Fexample.test%2F")
        );
    }
    #[test]
    fn builds_keyword_and_report_endpoints() {
        let ads = build_request(
            ReadOperation::AdsKeywordIdeas {
                customer: "123",
                body: serde_json::json!({}),
            },
            "token",
            Some("dev"),
        )
        .unwrap();
        assert_eq!(ads.uri().path(), "/v25/customers/123:generateKeywordIdeas");
        let query = vec![("metrics".into(), "ESTIMATED_EARNINGS".into())];
        let report = build_request(
            ReadOperation::AdSenseReport {
                account: "pub-1",
                query: &query,
            },
            "token",
            None,
        )
        .unwrap();
        assert_eq!(report.method(), Method::GET);
        assert_eq!(report.uri().path(), "/v2/accounts/pub-1/reports:generate");
        assert_eq!(report.uri().query(), Some("metrics=ESTIMATED_EARNINGS"));
    }
    #[test]
    fn ads_require_developer_token() {
        assert!(build_request(ReadOperation::AdsAccessibleCustomers, "token", None).is_err());
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    #[test]
    fn marketing_request_sorts_nested_wire_bytes() {
        let body = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        let request = build_request(
            ReadOperation::SearchConsoleInspect { body },
            "synthetic",
            None,
        )
        .unwrap();
        assert_eq!(request.body().as_ref(), br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
