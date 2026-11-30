//! Explicitly gated, read-only smoke test for the real recent-search endpoint.

use std::time::Duration;

use http::HeaderValue;
use noko_plugin_x_read::{
    recent_search::execute::{
        ApiOrigin, RecentSearchError, RecentSearchExecutor, RecentSearchOutcome,
    },
    sdk_reader::plan_recent_search,
};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_X=1 and NOKO_TEST_X_BEARER_TOKEN"]
async fn live_x_recent_search_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_X").as_deref() == Ok("1"),
        "live X test requires NOKO_TEST_LIVE_X=1"
    );

    let token = Zeroizing::new(
        std::env::var("NOKO_TEST_X_BEARER_TOKEN").unwrap_or_else(|_| {
            panic!("NOKO_TEST_X_BEARER_TOKEN is required for the opted-in live X test")
        }),
    );
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_X_BEARER_TOKEN must contain a nonempty bearer token"
    );
    let header = Zeroizing::new(format!("Bearer {}", token.as_str()));
    let mut authorization = HeaderValue::from_bytes(header.as_bytes()).unwrap_or_else(|_| {
        panic!("NOKO_TEST_X_BEARER_TOKEN cannot be included in an authorization header")
    });
    authorization.set_sensitive(true);
    drop(header);
    drop(token);

    let timeout = Duration::from_secs(15);
    let config = json!({
        "operation": "searchPosts",
        "arguments": {"query": "\"noko-live-read-smoke-fixture\"", "maxResults": 10}
    });
    let plan = plan_recent_search(&config, timeout, timeout)
        .expect("valid smoke request parameters")
        .expect("recent search plan");
    let executor = RecentSearchExecutor::new(ApiOrigin::X);
    match executor
        .execute(&plan, authorization, &CancellationToken::new())
        .await
    {
        Ok(RecentSearchOutcome::Page(page)) => {
            assert!(
                page.posts.len() <= 10,
                "live X response exceeded the page size"
            );
        }
        Ok(RecentSearchOutcome::ProviderFailure(status))
        | Ok(RecentSearchOutcome::ProviderFailureWithProblem(status, _))
        | Err(RecentSearchError::ProviderStatus(status))
        | Err(RecentSearchError::ProviderStatusWithProblem(status, _)) => {
            panic!("live X recent search returned HTTP {}", status.as_u16());
        }
        Err(_) => panic!("live X recent search could not be verified"),
    }
}
