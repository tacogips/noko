//! Single-attempt resumable video upload.
use crate::subscriptions::{MutationError, verify_channel};
use bytes::Bytes;
use http::{Request, StatusCode};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport};
use std::io::Read;
use tokio_util::sync::CancellationToken;

/// Upload metadata and declared media size.
pub struct VideoUpload<'a> {
    pub expected_channel: &'a str,
    pub title: &'a str,
    pub description: &'a str,
    pub size: u64,
    pub media_type: &'a str,
}

/// Create one upload session and send each chunk once, without retry.
pub async fn upload_video(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    upload: &VideoUpload<'_>,
    source: &mut impl Read,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, MutationError> {
    if !crate::valid_video_upload(upload.size, upload.title, upload.description)
        || upload.size == 0
        || upload.media_type.is_empty()
    {
        return Err(MutationError::InvalidRequest);
    }
    verify_channel(client, token, scope, upload.expected_channel, cancel).await?;
    let mut value =
        serde_json::json!({"snippet":{"title":upload.title,"description":upload.description}});
    value.sort_all_objects();
    let body = serde_json::to_vec(&value).map_err(|_| MutationError::InvalidRequest)?;
    let request = Request::post(
        "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet",
    )
    .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
    .header(
        http::header::CONTENT_TYPE,
        "application/json; charset=UTF-8",
    )
    .header("x-upload-content-length", upload.size.to_string())
    .header("x-upload-content-type", upload.media_type)
    .body(Bytes::from(body))
    .map_err(|_| MutationError::InvalidRequest)?;
    let (status, headers, _) = crate::execute_with_headers(client, request, cancel)
        .await
        .map_err(|_| MutationError::Transport)?;
    if !status.is_success() {
        return Err(MutationError::Transport);
    }
    let location = headers
        .get(http::header::LOCATION)
        .and_then(|v| v.to_str().ok())
        .filter(|v| crate::valid_upload_session_url(v))
        .ok_or(MutationError::InvalidRequest)?;
    let mut offset = 0u64;
    while offset < upload.size {
        let length = (upload.size - offset).min(crate::VIDEO_CHUNK_SIZE) as usize;
        let mut chunk = vec![0; length];
        source
            .read_exact(&mut chunk)
            .map_err(|_| MutationError::InvalidRequest)?;
        let end = offset + length as u64 - 1;
        let request = Request::put(location)
            .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
            .header(http::header::CONTENT_TYPE, upload.media_type)
            .header(
                http::header::CONTENT_RANGE,
                format!("bytes {offset}-{end}/{}", upload.size),
            )
            .body(Bytes::from(chunk))
            .map_err(|_| MutationError::InvalidRequest)?;
        let (status, headers, body) = crate::execute_with_headers(client, request, cancel)
            .await
            .map_err(|_| MutationError::Transport)?;
        if end + 1 == upload.size {
            return if status.is_success() {
                Ok(body)
            } else {
                Err(MutationError::Transport)
            };
        }
        let expected_range = format!("bytes=0-{end}");
        if !chunk_can_continue(
            status.as_u16(),
            headers
                .get(http::header::RANGE)
                .and_then(|v| v.to_str().ok()),
            &expected_range,
        ) {
            return Err(MutationError::Transport);
        }
        offset = end + 1;
    }
    Err(MutationError::InvalidRequest)
}

pub(crate) fn chunk_can_continue(status: u16, range: Option<&str>, expected_range: &str) -> bool {
    status == StatusCode::PERMANENT_REDIRECT.as_u16() && range == Some(expected_range)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rejects_readonly_before_network() {
        let client = YouTubeTransport::default();
        let info = VideoUpload {
            expected_channel: "ch",
            title: "test",
            description: "",
            size: 1,
            media_type: "video/mp4",
        };
        let result = upload_video(
            &client,
            "token",
            YouTubeScope::Readonly,
            &info,
            &mut &b"x"[..],
            &CancellationToken::new(),
        )
        .await;
        assert!(matches!(result, Err(MutationError::PermissionDenied)));
    }
}
