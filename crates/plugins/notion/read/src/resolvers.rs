//! Bounded child-page discovery and native file readback.
use std::future::Future;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::Request;
use noko_plugin_notion_core::{
    MAX_TRANSFER_BYTES,
    transfer::{image_content_type, trusted_file_url},
    transport::Transport,
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

#[derive(Debug, thiserror::Error)]
pub enum ResolveError {
    #[error("invalid read input or response")]
    Invalid,
    #[error("child page scan exceeded 100 pages")]
    ScanLimit,
    #[error("file download failed")]
    Download,
    #[error("page request failed: {0}")]
    Page(String),
}

/// Search up to 100 pages of 100 child blocks using the supplied page fetcher.
pub async fn find_child_page<F, Fut>(
    parent: &str,
    title: &str,
    mut fetch: F,
) -> Result<Value, ResolveError>
where
    F: FnMut(String, Option<String>) -> Fut,
    Fut: Future<Output = Result<Value, ResolveError>>,
{
    uuid::Uuid::parse_str(parent).map_err(|_| ResolveError::Invalid)?;
    if title.is_empty() || title.chars().count() > 2_000 {
        return Err(ResolveError::Invalid);
    }
    let mut cursor = None;
    for _ in 0..100 {
        let page = fetch(parent.to_owned(), cursor).await?;
        let results = page
            .get("results")
            .and_then(Value::as_array)
            .ok_or(ResolveError::Invalid)?;
        if results.len() > 100 {
            return Err(ResolveError::Invalid);
        }
        let more = page
            .get("has_more")
            .and_then(Value::as_bool)
            .ok_or(ResolveError::Invalid)?;
        for item in results {
            if item.get("type").and_then(Value::as_str) != Some("child_page")
                || item.get("archived").and_then(Value::as_bool) == Some(true)
                || item.get("in_trash").and_then(Value::as_bool) == Some(true)
                || item.pointer("/child_page/title").and_then(Value::as_str) != Some(title)
            {
                continue;
            }
            let id = item
                .get("id")
                .and_then(Value::as_str)
                .ok_or(ResolveError::Invalid)?;
            uuid::Uuid::parse_str(id).map_err(|_| ResolveError::Invalid)?;
            return Ok(json!({"id": id, "found": true}));
        }
        if !more {
            return Ok(json!({"id": null, "found": false}));
        }
        cursor = Some(
            page.get("next_cursor")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or(ResolveError::Invalid)?
                .to_owned(),
        );
    }
    Err(ResolveError::ScanLimit)
}

/// Extract a trusted provider URL only from the exact requested native block.
pub fn native_download_url<'a>(
    block: &'a Value,
    expected_id: &str,
    image: bool,
) -> Result<&'a str, ResolveError> {
    let expected = uuid::Uuid::parse_str(expected_id).map_err(|_| ResolveError::Invalid)?;
    let actual = block
        .get("id")
        .and_then(Value::as_str)
        .and_then(|id| uuid::Uuid::parse_str(id).ok())
        .ok_or(ResolveError::Invalid)?;
    let kind = if image { "image" } else { "file" };
    if actual != expected
        || block.get("object").and_then(Value::as_str) != Some("block")
        || block.get("type").and_then(Value::as_str) != Some(kind)
    {
        return Err(ResolveError::Invalid);
    }
    let node = block.get(kind).ok_or(ResolveError::Invalid)?;
    if node.get("type").and_then(Value::as_str) != Some("file") {
        return Err(ResolveError::Invalid);
    }
    let url = node
        .pointer("/file/url")
        .and_then(Value::as_str)
        .filter(|url| trusted_file_url(url))
        .ok_or(ResolveError::Invalid)?;
    Ok(url)
}

/// Download a freshly read native block's file without sending provider credentials.
pub async fn download_block(
    block: &Value,
    id: &str,
    image: bool,
    cancel: &CancellationToken,
) -> Result<Value, ResolveError> {
    let url = native_download_url(block, id, image)?;
    let request = Request::get(url)
        .body(Bytes::new())
        .map_err(|_| ResolveError::Invalid)?;
    let response = Transport::new()
        .execute(request, cancel, MAX_TRANSFER_BYTES)
        .await
        .map_err(|_| ResolveError::Download)?;
    if !response.status.is_success() || response.body.is_empty() {
        return Err(ResolveError::Download);
    }
    let content_type = if image {
        Some(image_content_type(&response.body).ok_or(ResolveError::Invalid)?)
    } else {
        None
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, &response.body);
    let sha256: String = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let mut result = json!({"blockId": id, "byteCount": response.body.len(), "sha256": sha256, "dataBase64": STANDARD.encode(&response.body)});
    if let Some(content_type) = content_type {
        result["contentType"] = json!(content_type);
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "00000000-0000-4000-8000-000000000000";
    #[tokio::test]
    async fn finds_matching_live_page_and_follows_cursor() {
        let found = find_child_page(ID, "Title", |_, cursor| async move {
            Ok(if cursor.is_none() { json!({"results":[],"has_more":true,"next_cursor":"next"}) } else {
                json!({"results":[{"id": ID,"type":"child_page","child_page":{"title":"Title"}}],"has_more":false})
            })
        }).await.unwrap();
        assert_eq!(found["id"], ID);
    }
    #[tokio::test]
    async fn scan_refuses_missing_cursor_and_enforces_limit() {
        assert!(matches!(
            find_child_page(ID, "x", |_, _| async {
                Ok(json!({"results":[],"has_more":true}))
            })
            .await,
            Err(ResolveError::Invalid)
        ));
        assert!(matches!(
            find_child_page(ID, "x", |_, _| async {
                Ok(json!({"results":[],"has_more":true,"next_cursor":"next"}))
            })
            .await,
            Err(ResolveError::ScanLimit)
        ));
    }
    #[test]
    fn native_download_requires_identity_kind_and_trusted_url() {
        let block = json!({"id":ID,"object":"block","type":"file","file":{"type":"file","file":{"url":"https://prod-files-secure.s3.us-west-2.amazonaws.com/a"}}});
        assert!(native_download_url(&block, ID, false).is_ok());
        assert!(native_download_url(&block, ID, true).is_err());
        let mut bad = block;
        bad["file"]["file"]["url"] = json!("https://evil.test/a");
        assert!(native_download_url(&bad, ID, false).is_err());
    }
}
