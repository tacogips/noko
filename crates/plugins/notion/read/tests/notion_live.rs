use std::time::Duration;

use http::{Method, StatusCode};
use noko_plugin_notion_core::transport::{Transport, notion_request};
use serde::Deserialize;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
struct Identity<'a> {
    object: &'a str,
    id: &'a str,
}

#[tokio::test]
#[ignore = "requires explicit live Notion opt-in and a dedicated test integration token"]
async fn live_notion_me() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_NOTION").as_deref() == Ok("1"),
        "live Notion test requires NOKO_TEST_LIVE_NOTION=1"
    );
    let token = std::env::var("NOKO_TEST_NOTION_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Notion test requires NOKO_TEST_NOTION_ACCESS_TOKEN"));
    assert!(
        !token.trim().is_empty(),
        "live Notion test requires NOKO_TEST_NOTION_ACCESS_TOKEN"
    );

    let request = notion_request(Method::GET, "users/me", None, &token)
        .unwrap_or_else(|_| panic!("live Notion identity request is invalid"));
    let cancel = CancellationToken::new();
    let transport = Transport::new();
    let result = tokio::time::timeout(
        Duration::from_secs(10),
        transport.execute(request, &cancel, 16 * 1024),
    )
    .await;
    let Ok(Ok(response)) = result else {
        panic!("live Notion identity request failed");
    };
    assert!(
        response.status == StatusCode::OK,
        "live Notion identity request returned an unexpected status"
    );
    let body = Zeroizing::new(response.body);
    let shape = serde_json::from_slice::<Identity<'_>>(&body)
        .is_ok_and(|user| user.object == "user" && uuid::Uuid::parse_str(user.id).is_ok());
    assert!(shape, "live Notion identity response has an invalid shape");
}
