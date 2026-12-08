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
    download_block_with(block, id, image, cancel, &DownloadDestination::default()).await
}

#[cfg(test)]
pub(crate) async fn download_block_loopback(
    block: &Value,
    id: &str,
    image: bool,
    cancel: &CancellationToken,
    origin: &str,
) -> Result<Value, ResolveError> {
    download_block_with(
        block,
        id,
        image,
        cancel,
        &DownloadDestination {
            loopback: Some(origin.to_owned()),
        },
    )
    .await
}

#[derive(Default)]
struct DownloadDestination {
    #[cfg(test)]
    loopback: Option<String>,
}

impl DownloadDestination {
    /// The public-only transport, except for a test-build loopback fixture.
    fn transport(&self) -> Transport {
        #[cfg(test)]
        if self.loopback.is_some() {
            return Transport::loopback_fixture();
        }
        Transport::new()
    }
}

async fn download_block_with(
    block: &Value,
    id: &str,
    image: bool,
    cancel: &CancellationToken,
    destination: &DownloadDestination,
) -> Result<Value, ResolveError> {
    let url = native_download_url(block, id, image)?;
    #[cfg(test)]
    let url = if let Some(origin) = &destination.loopback {
        let target = url::Url::parse(origin).expect("loopback origin");
        assert_eq!(target.scheme(), "http");
        assert_eq!(target.host_str(), Some("127.0.0.1"));
        assert_eq!(target.path(), "/");
        assert!(target.query().is_none() && target.fragment().is_none());
        let source = url::Url::parse(url).expect("validated provider URL");
        let path = match source.query() {
            Some(query) => format!("{}?{query}", source.path()),
            None => source.path().to_owned(),
        };
        format!("{}{}", origin.trim_end_matches('/'), path)
    } else {
        url.to_owned()
    };
    let request = Request::get(url)
        .body(Bytes::new())
        .map_err(|_| ResolveError::Invalid)?;
    let response = destination
        .transport()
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
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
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

    #[tokio::test]
    async fn native_download_wire_is_credential_free_and_bounded() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/image"))
            .respond_with(
                ResponseTemplate::new(200).set_body_bytes(b"\x89PNG\r\n\x1a\nsynthetic".to_vec()),
            )
            .expect(1)
            .mount(&server)
            .await;
        let block = json!({"id":ID,"object":"block","type":"image","image":{"type":"file","file":{"url":"https://prod-files-secure.s3.us-west-2.amazonaws.com/image?synthetic=1"}}});
        let destination = DownloadDestination {
            loopback: Some(server.uri()),
        };
        let result = download_block_loopback(
            &block,
            ID,
            true,
            &CancellationToken::new(),
            destination.loopback.as_deref().unwrap(),
        )
        .await
        .unwrap();
        assert_eq!(result["contentType"], "image/png");
        assert_eq!(result["byteCount"], 17);
        assert_eq!(
            result["dataBase64"],
            STANDARD.encode(b"\x89PNG\r\n\x1a\nsynthetic")
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert!(!requests[0].headers.contains_key("authorization"));
        assert_eq!(requests[0].url.query(), Some("synthetic=1"));
    }

    #[tokio::test]
    async fn native_download_rejects_redirect_and_oversize_without_leaking_body() {
        for response in [
            ResponseTemplate::new(302).insert_header("Location", "/target"),
            ResponseTemplate::new(200).set_body_bytes(vec![b'x'; MAX_TRANSFER_BYTES + 1]),
        ] {
            let server = MockServer::start().await;
            Mock::given(path("/file"))
                .respond_with(response)
                .expect(1)
                .mount(&server)
                .await;
            Mock::given(path("/target"))
                .respond_with(ResponseTemplate::new(200))
                .expect(0)
                .mount(&server)
                .await;
            let block = json!({"id":ID,"object":"block","type":"file","file":{"type":"file","file":{"url":"https://prod-files-secure.s3.us-west-2.amazonaws.com/file"}}});
            let result = download_block_with(
                &block,
                ID,
                false,
                &CancellationToken::new(),
                &DownloadDestination {
                    loopback: Some(server.uri()),
                },
            )
            .await;
            assert!(matches!(result, Err(ResolveError::Download)));
            assert_eq!(server.received_requests().await.unwrap().len(), 1);
        }
    }
}
