//! Builders for direct JSON mutations. Composite operations require orchestration.
use bytes::Bytes;
use http::{Method, Request, header};
use serde_json::{Map, Value};
use url::Url;

use noko_plugin_notion_core::{BASE_URL, MAX_JSON_BODY, NOTION_VERSION};

/// An invalid or unsupported mutation request.
#[derive(Debug, thiserror::Error)]
#[error("invalid mutation: {0}")]
pub struct MutationError(pub &'static str);

/// Build a direct provider mutation request without dispatching it.
/// Identifiers are encoded as URL path segments and cannot alter the target route.
pub fn build_request(
    name: &str,
    arguments: &Map<String, Value>,
    token: &str,
) -> Result<Request<Bytes>, MutationError> {
    if token.is_empty() {
        return Err(MutationError("missing token"));
    }
    let (method, resource, id_key, suffix) = match name {
        "createPage" => (Method::POST, "pages", None, None),
        "updatePage" | "archivePage" | "restorePage" => {
            (Method::PATCH, "pages", Some("pageId"), None)
        }
        "appendBlocks" => (Method::PATCH, "blocks", Some("blockId"), Some("children")),
        "updateBlock" => (Method::PATCH, "blocks", Some("blockId"), None),
        "deleteBlock" => (Method::DELETE, "blocks", Some("blockId"), None),
        "updateMarkdown" => (Method::PATCH, "pages", Some("pageId"), Some("markdown")),
        "createFileUpload" | "createAttachmentUpload" => (Method::POST, "file_uploads", None, None),
        _ => return Err(MutationError("unsupported or composite operation")),
    };
    let mut url = Url::parse(BASE_URL).map_err(|_| MutationError("invalid base URL"))?;
    {
        let mut segments = url
            .path_segments_mut()
            .map_err(|_| MutationError("invalid base URL"))?;
        segments.pop_if_empty().push(resource);
        if let Some(key) = id_key {
            let id = arguments
                .get(key)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or(MutationError("missing identifier"))?;
            segments.push(id);
        }
        if let Some(segment) = suffix {
            segments.push(segment);
        }
    }
    let mut body = arguments.clone();
    if let Some(key) = id_key {
        body.remove(key);
    }
    match name {
        "archivePage" => {
            body.insert("archived".into(), Value::Bool(true));
        }
        "restorePage" => {
            body.insert("archived".into(), Value::Bool(false));
        }
        _ => {}
    }
    let mut body = Value::Object(body);
    body.sort_all_objects();
    let bytes = serde_json::to_vec(&body).map_err(|_| MutationError("invalid body"))?;
    if bytes.len() > MAX_JSON_BODY {
        return Err(MutationError("body exceeds limit"));
    }
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header("Notion-Version", NOTION_VERSION)
        .body(Bytes::from(bytes))
        .map_err(|_| MutationError("invalid request header"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn encodes_identifier_and_sets_archived_without_routing_injection() {
        let args = json!({"pageId":"a/b"}).as_object().unwrap().clone();
        let request = build_request("archivePage", &args, "token").unwrap();
        assert_eq!(request.uri().path(), "/v1/pages/a%2Fb");
        assert_eq!(request.method(), Method::PATCH);
        assert_eq!(
            serde_json::from_slice::<Value>(request.body()).unwrap(),
            json!({"archived":true})
        );
    }
    #[test]
    fn refuses_unimplemented_or_invalid_requests() {
        assert!(build_request("ensurePagePath", &Map::new(), "token").is_err());
        assert!(build_request("deleteBlock", &Map::new(), "token").is_err());
        assert!(build_request("createPage", &Map::new(), "bad\nheader").is_err());
    }
}
