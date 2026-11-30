use super::{Resource, get_resource_at};
use http::StatusCode;
use noko_plugin_youtube_core::YouTubeTransport;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param, query_param_is_missing},
};

const FAKE_TOKEN: &str = "fake-offline-youtube-token";
const FIRST_CHANNEL: &str = "UCsyntheticOfflineFirst1";
const LAST_CHANNEL: &str = "UCsyntheticOfflineFinal2";
const OPAQUE_CURSOR: &str = "offline+/%2F==☃";

#[tokio::test]
async fn offline_channels_preserve_an_invented_provider_cursor() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/youtube/v3/channels"))
        .and(query_param("part", "id"))
        .and(query_param("mine", "true"))
        .and(query_param("maxResults", "1"))
        .and(query_param_is_missing("pageToken"))
        .and(header("authorization", "Bearer fake-offline-youtube-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kind": "youtube#channelListResponse",
            "etag": "offline-fixture-etag-01",
            "nextPageToken": OPAQUE_CURSOR,
            "pageInfo": {"totalResults": 2, "resultsPerPage": 1},
            "items": [{"kind": "youtube#channel", "id": FIRST_CHANNEL}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/youtube/v3/channels"))
        .and(query_param("part", "id"))
        .and(query_param("mine", "true"))
        .and(query_param("maxResults", "1"))
        .and(query_param("pageToken", OPAQUE_CURSOR))
        .and(header("authorization", "Bearer fake-offline-youtube-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kind": "youtube#channelListResponse",
            "etag": "offline-fixture-etag-02",
            "pageInfo": {"totalResults": 2, "resultsPerPage": 1},
            "items": [{"kind": "youtube#channel", "id": LAST_CHANNEL}]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let transport = YouTubeTransport::default();
    let cancel = CancellationToken::new();
    let origin = server.uri();
    let query = [("part", "id"), ("mine", "true"), ("maxResults", "1")];
    let (status, body) = get_resource_at(
        &transport,
        &origin,
        Resource::Channels,
        FAKE_TOKEN,
        &query,
        &cancel,
    )
    .await
    .unwrap();
    assert_eq!(status, StatusCode::OK);
    let first: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(first["items"][0]["id"], FIRST_CHANNEL);
    let cursor = first["nextPageToken"].as_str().unwrap();
    assert_eq!(cursor, OPAQUE_CURSOR);

    let mut query = query.to_vec();
    query.push(("pageToken", cursor));
    let (status, body) = get_resource_at(
        &transport,
        &origin,
        Resource::Channels,
        FAKE_TOKEN,
        &query,
        &cancel,
    )
    .await
    .unwrap();
    assert_eq!(status, StatusCode::OK);
    let last: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(last["items"][0]["id"], LAST_CHANNEL);
    assert!(last.get("nextPageToken").is_none());
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn offline_channels_do_not_retry_failures_or_follow_redirects() {
    for status in [307, 429, 503] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .and(header("authorization", "Bearer fake-offline-youtube-token"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/unexpected-fixture-target")
                    .set_body_json(json!({"fixture":"invented provider failure"})),
            )
            .expect(1)
            .mount(&server)
            .await;

        let (observed, _) = get_resource_at(
            &YouTubeTransport::default(),
            &server.uri(),
            Resource::Channels,
            FAKE_TOKEN,
            &[("part", "id"), ("mine", "true"), ("maxResults", "1")],
            &CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(observed.as_u16(), status);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
