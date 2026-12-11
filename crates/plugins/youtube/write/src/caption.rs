//! Caption insertion with target ownership checks.
use crate::{privacy::verify_video_owner, subscriptions::MutationError};
use bytes::Bytes;
use http::{Request, StatusCode};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport};
use tokio_util::sync::CancellationToken;

/// Caption metadata and media.
pub struct CaptionUpload<'a> {
    pub expected_channel: &'a str,
    pub video_id: &'a str,
    pub name: &'a str,
    pub language: &'a str,
    pub media_type: &'a str,
    pub data: &'a [u8],
}

/// Verify target ownership and send one multipart insertion request.
pub async fn insert_caption(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    caption: &CaptionUpload<'_>,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), MutationError> {
    if !crate::valid_caption_upload(caption.data.len() as u64, caption.name)
        || caption.language.is_empty()
        || caption.media_type.is_empty()
        || caption.media_type.contains(['\r', '\n'])
    {
        return Err(MutationError::InvalidRequest);
    }
    verify_video_owner(
        client,
        token,
        scope,
        caption.expected_channel,
        caption.video_id,
        cancel,
    )
    .await?;
    let boundary = format!("noko-{}", uuid::Uuid::new_v4());
    let mut metadata_value = serde_json::json!({"snippet":{"videoId":caption.video_id,"name":caption.name,"language":caption.language}});
    metadata_value.sort_all_objects();
    let metadata =
        serde_json::to_vec(&metadata_value).map_err(|_| MutationError::InvalidRequest)?;
    let mut body = format!("--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n")
        .into_bytes();
    body.extend_from_slice(&metadata);
    body.extend_from_slice(
        format!(
            "\r\n--{boundary}\r\nContent-Type: {}\r\n\r\n",
            caption.media_type
        )
        .as_bytes(),
    );
    body.extend_from_slice(caption.data);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let request = Request::post(
        "https://www.googleapis.com/upload/youtube/v3/captions?uploadType=multipart&part=snippet",
    )
    .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
    .header(
        http::header::CONTENT_TYPE,
        format!("multipart/related; boundary={boundary}"),
    )
    .body(Bytes::from(body))
    .map_err(|_| MutationError::InvalidRequest)?;
    crate::execute(client, request, cancel)
        .await
        .map_err(|_| MutationError::Transport)
}
