//! Explicitly enabled Firecrawl account readiness using the read-only Credit Usage API.

use std::time::Duration;

use noko_plugin_web_core::ssrf::ExecContext;
use noko_plugin_web_scrape::{Backend, fetch_hosted};
use serde::Deserialize;
use url::Url;
use zeroize::Zeroizing;

const CREDIT_USAGE_URL: &str = "https://api.firecrawl.dev/v2/team/credit-usage";

#[derive(Deserialize)]
struct CreditUsage {
    success: bool,
    data: Credits,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Credits {
    remaining_credits: f64,
    plan_credits: f64,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_FIRECRAWL=1 and a dedicated Firecrawl test-team key"]
async fn live_firecrawl_credit_usage_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_FIRECRAWL").as_deref() == Ok("1"),
        "live Firecrawl test requires NOKO_TEST_LIVE_FIRECRAWL=1"
    );
    let key = std::env::var("NOKO_TEST_FIRECRAWL_API_KEY")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Firecrawl test requires NOKO_TEST_FIRECRAWL_API_KEY"));
    assert!(
        !key.is_empty() && key.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_FIRECRAWL_API_KEY must contain a nonempty API key"
    );

    let endpoint = Url::parse(CREDIT_USAGE_URL)
        .unwrap_or_else(|_| panic!("invalid fixed Firecrawl readiness endpoint"));
    let response = tokio::time::timeout(
        Duration::from_secs(15),
        fetch_hosted(
            Backend::Firecrawl,
            &endpoint,
            &key,
            ExecContext::StandaloneCli {
                allow_private: false,
            },
            false,
            16 * 1024,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live Firecrawl credit usage request timed out"))
    .unwrap_or_else(|_| panic!("live Firecrawl credit usage request failed"));

    assert!(
        response.status().is_success(),
        "live Firecrawl credit usage returned HTTP {}",
        response.status().as_u16()
    );
    let usage: CreditUsage = serde_json::from_slice(response.body())
        .unwrap_or_else(|_| panic!("live Firecrawl credit usage has an unexpected shape"));
    assert!(
        usage.success
            && usage.data.remaining_credits.is_finite()
            && usage.data.plan_credits.is_finite(),
        "live Firecrawl credit usage has an unexpected shape"
    );
}
