//! Explicit opt-in smoke checks; ordinary test runs never contact providers.
use noko_publicweb::{
    discovery::providers::Provider,
    dns::{ResolverService, SystemResolver},
    transport::{FetchBudget, FetchOptions, Fetcher},
};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

async fn smoke(provider: Provider, env_name: &str) {
    assert_eq!(
        std::env::var(env_name).ok().as_deref(),
        Some("1"),
        "provider opt-in required"
    );
    let fetcher = Fetcher::new(ResolverService::new(SystemResolver));
    let url = provider
        .url("Rust programming language official documentation")
        .unwrap();
    let options = FetchOptions {
        timeout: Duration::from_secs(25),
        body_limit: 500_000,
        blocked_hosts: &["x.com", "twitter.com"],
        ..FetchOptions::default()
    };
    let mut budget = FetchBudget {
        requests_remaining: 1,
        bytes_remaining: 500_000,
    };
    let response = fetcher
        .fetch_budgeted(&url, &options, &CancellationToken::new(), &mut budget)
        .await;
    assert_eq!(
        budget.requests_remaining, 0,
        "provider dispatch budget was not charged"
    );
    assert!(response.is_ok(), "provider smoke failed");
    let response = response.unwrap();
    assert_eq!(response.status, 200, "provider returned non-success status");
    assert!(
        noko_publicweb::discovery::providers::parse(provider, &response.body).is_ok(),
        "provider response could not be parsed"
    );
}
macro_rules! live {
    ($name:ident, $provider:expr, $env:literal) => {
        #[tokio::test]
        #[ignore = "requires explicit per-provider opt-in"]
        async fn $name() {
            smoke($provider, $env).await;
        }
    };
}
live!(bing, Provider::Bing, "NOKO_TEST_LIVE_DISCOVERY_BING");
live!(
    duckduckgo,
    Provider::DuckDuckGo,
    "NOKO_TEST_LIVE_DISCOVERY_DUCKDUCKGO"
);
live!(github, Provider::Github, "NOKO_TEST_LIVE_DISCOVERY_GITHUB");
live!(
    hacker_news,
    Provider::HackerNews,
    "NOKO_TEST_LIVE_DISCOVERY_HN"
);
