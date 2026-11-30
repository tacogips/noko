//! Explicitly enabled read-only readiness for a dedicated Google Cloud test project.

use std::time::Duration;

use noko_plugin_gservice_read::{ServiceStateError, get_service_state};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GSERVICE=1 and dedicated Google Cloud test configuration"]
async fn live_gservice_service_state() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GSERVICE").as_deref() == Ok("1"),
        "live Google Service test requires NOKO_TEST_LIVE_GSERVICE=1"
    );
    let token = std::env::var("NOKO_TEST_GSERVICE_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Google Service test requires NOKO_TEST_GSERVICE_ACCESS_TOKEN")
        });
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_GSERVICE_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let project = std::env::var("NOKO_TEST_GSERVICE_PROJECT_NUMBER").unwrap_or_else(|_| {
        panic!("live Google Service test requires NOKO_TEST_GSERVICE_PROJECT_NUMBER")
    });
    assert!(
        !project.is_empty() && project.bytes().all(|byte| byte.is_ascii_digit()),
        "NOKO_TEST_GSERVICE_PROJECT_NUMBER must contain a test project number"
    );

    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        get_service_state(&project, "serviceusage.googleapis.com", &token, &cancel),
    )
    .await
    .unwrap_or_else(|_| panic!("live Google Service state read timed out"));

    match result {
        Ok(_) => {}
        Err(ServiceStateError::Provider(status)) => {
            panic!("live Google Service returned HTTP {}", status.as_u16())
        }
        Err(_) => panic!("live Google Service state read could not be verified"),
    }
}
