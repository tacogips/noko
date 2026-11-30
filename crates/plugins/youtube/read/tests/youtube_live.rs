//! Read-only readiness test for an explicitly opted-in YouTube test account.

use std::time::Duration;

use noko_plugin_youtube_core::YouTubeTransport;
use noko_plugin_youtube_read::{Resource, get_resource};
use serde::{Deserialize, de::IgnoredAny};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[derive(Deserialize)]
struct ChannelPage {
    kind: String,
    items: Vec<IgnoredAny>,
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_YOUTUBE=1 and a dedicated read-only access token"]
async fn live_youtube_channels_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_YOUTUBE").as_deref() == Ok("1"),
        "live YouTube test requires NOKO_TEST_LIVE_YOUTUBE=1"
    );
    let token = Zeroizing::new(
        std::env::var("NOKO_TEST_YOUTUBE_ACCESS_TOKEN").unwrap_or_else(|_| {
            panic!("live YouTube test requires NOKO_TEST_YOUTUBE_ACCESS_TOKEN")
        }),
    );
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_YOUTUBE_ACCESS_TOKEN must contain a nonempty bearer token"
    );
    let transport = YouTubeTransport::default();
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let (status, body) = tokio::time::timeout(
        Duration::from_secs(15),
        get_resource(
            &transport,
            Resource::Channels,
            token.as_str(),
            &[("part", "id"), ("mine", "true"), ("maxResults", "1")],
            &cancel,
        ),
    )
    .await
    .unwrap_or_else(|_| panic!("live YouTube channel request timed out"))
    .unwrap_or_else(|_| panic!("live YouTube channel request could not be verified"));
    assert!(
        status.is_success(),
        "live YouTube channels returned HTTP {}",
        status.as_u16()
    );
    let page: ChannelPage = serde_json::from_slice(&body)
        .unwrap_or_else(|_| panic!("live YouTube returned an unexpected channel list shape"));
    assert!(
        page.kind == "youtube#channelListResponse" && page.items.len() <= 1,
        "live YouTube returned an unexpected channel list shape"
    );
}
