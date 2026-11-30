//! Opt-in current-user smoke for a dedicated X test account.
//!
//! X requires an OAuth 2.0 user access token with `tweet.read` and `users.read`.
//! See https://docs.x.com/x-api/users/get-my-user.

use std::{num::NonZeroU64, time::Duration};

use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    graphql_read::Projection,
    recent_search::execute::{ApiOrigin, ReadExecutor, ReadOutcome, ReadPage, RecentSearchError},
};
use tokio_util::sync::CancellationToken;

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_X_ACCOUNT=1 and a dedicated NOKO_TEST_X_USER_BEARER_TOKEN"]
async fn live_x_account_me_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_X_ACCOUNT").as_deref() == Ok("1"),
        "live X account test requires NOKO_TEST_LIVE_X_ACCOUNT=1"
    );
    let token = std::env::var("NOKO_TEST_X_USER_BEARER_TOKEN")
        .map(Secret::new)
        .unwrap_or_else(|_| panic!("live X account test requires NOKO_TEST_X_USER_BEARER_TOKEN"));
    assert!(
        !token.expose().is_empty() && token.expose().bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_X_USER_BEARER_TOKEN must contain a nonempty OAuth 2.0 user access token"
    );

    let timeout = Duration::from_secs(15);
    let (plan, _) = Projection::plan("{ accountMe { id username } }", timeout)
        .unwrap_or_else(|_| panic!("invalid fixed live X account read"));
    let executor = ReadExecutor::new(ApiOrigin::X)
        .with_response_limit(NonZeroU64::new(16 * 1024).expect("nonzero account response limit"));
    let cancel = CancellationToken::new();
    let report = tokio::time::timeout(
        timeout,
        executor.execute_read_bearer_with_diagnostics(&plan, &token, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live X account read timed out"));

    match report.result {
        Ok(ReadOutcome::Page(ReadPage::AccountMe(profile))) => {
            assert!(
                !profile.id.is_empty()
                    && profile.id.bytes().all(|byte| byte.is_ascii_digit())
                    && !profile.username.is_empty(),
                "live X account response has an unexpected shape"
            );
            assert!(
                report
                    .resource_usage
                    .is_some_and(|usage| usage.http_responses == 1),
                "live X account read did not report exactly one response"
            );
        }
        Ok(ReadOutcome::ProviderFailure(status))
        | Ok(ReadOutcome::ProviderFailureWithProblem(status, _))
        | Err(RecentSearchError::ProviderStatus(status))
        | Err(RecentSearchError::ProviderStatusWithProblem(status, _)) => {
            panic!("live X account read returned HTTP {}", status.as_u16());
        }
        _ => panic!("live X account read could not be verified"),
    }
}
