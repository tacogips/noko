//! Video privacy updates with authenticated ownership checks.
use crate::subscriptions::{MutationError, verify_channel};
use bytes::Bytes;
use http::{Request, StatusCode};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport, models::PrivacyStatus};
use tokio_util::sync::CancellationToken;

/// Set privacy only after verifying both the authenticated channel and video owner.
pub async fn set_privacy(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    expected_channel: &str,
    video_id: &str,
    privacy: PrivacyStatus,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), MutationError> {
    verify_video_owner(client, token, scope, expected_channel, video_id, cancel).await?;
    let mut value = serde_json::json!({"id": video_id, "status": {"privacyStatus": privacy}});
    value.sort_all_objects();
    let payload = serde_json::to_vec(&value).map_err(|_| MutationError::InvalidRequest)?;
    let request = Request::put("https://www.googleapis.com/youtube/v3/videos?part=status")
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(Bytes::from(payload))
        .map_err(|_| MutationError::InvalidRequest)?;
    crate::execute(client, request, cancel)
        .await
        .map_err(|_| MutationError::Transport)
}

pub(crate) async fn verify_video_owner(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    expected_channel: &str,
    video_id: &str,
    cancel: &CancellationToken,
) -> Result<(), MutationError> {
    if video_id.is_empty() {
        return Err(MutationError::InvalidRequest);
    }
    verify_channel(client, token, scope, expected_channel, cancel).await?;
    let mut url = url::Url::parse("https://www.googleapis.com/youtube/v3/videos")
        .map_err(|_| MutationError::InvalidRequest)?;
    url.query_pairs_mut()
        .append_pair("part", "snippet")
        .append_pair("id", video_id);
    let request = Request::get(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Bytes::new())
        .map_err(|_| MutationError::InvalidRequest)?;
    let (status, body) = crate::execute(client, request, cancel)
        .await
        .map_err(|_| MutationError::Transport)?;
    if !status.is_success() {
        return Err(MutationError::PermissionDenied);
    }
    let json: serde_json::Value =
        serde_json::from_slice(&body).map_err(|_| MutationError::PermissionDenied)?;
    let items = json
        .get("items")
        .and_then(serde_json::Value::as_array)
        .ok_or(MutationError::PermissionDenied)?;
    if items.len() != 1
        || items[0]
            .pointer("/snippet/channelId")
            .and_then(serde_json::Value::as_str)
            != Some(expected_channel)
        || items[0].get("id").and_then(serde_json::Value::as_str) != Some(video_id)
    {
        return Err(MutationError::PermissionDenied);
    }
    Ok(())
}
