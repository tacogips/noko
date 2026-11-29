#![forbid(unsafe_code)]

pub mod operations;

/// A read request relative to the Graph API version root.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadRequest {
    pub path: String,
}

/// Supported Instagram read operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReadOperation {
    Account,
    Media,
    Comments,
    Insights,
    Stories,
    OEmbed,
    Hashtags,
    Mentions,
    Shopping,
    Messaging,
}

impl ReadOperation {
    /// Parse the reader command name.
    pub fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "account" => Self::Account,
            "media" => Self::Media,
            "comments" => Self::Comments,
            "insights" => Self::Insights,
            "stories" => Self::Stories,
            "oembed" => Self::OEmbed,
            "hashtags" => Self::Hashtags,
            "mentions" => Self::Mentions,
            "shopping" => Self::Shopping,
            "messaging" => Self::Messaging,
            _ => return None,
        })
    }
}

/// Plan reads without accepting arbitrary Graph paths or unsafe pagination cursors.
pub struct ReaderService;

/// The data and pagination fields returned by a Graph read.
#[derive(Debug, PartialEq)]
pub struct ReadResponse {
    pub data: serde_json::Value,
    pub paging: Option<serde_json::Value>,
}

impl ReaderService {
    /// Perform one read using the Graph origin for the selected login mode.
    pub async fn execute(
        request: &ReadRequest,
        mode: noko_plugin_instagram_core::transport::LoginMode,
        token: &str,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> Result<ReadResponse, &'static str> {
        use noko_plugin_instagram_core::transport::{execute_once, graph_request};
        let request = graph_request(
            mode,
            http::Method::GET,
            &request.path,
            token,
            bytes::Bytes::new(),
        )?;
        let body = execute_once(request, cancel).await?;
        Self::decode(&body)
    }

    /// Decode collection and singleton responses without dropping paging.
    pub fn decode(body: &[u8]) -> Result<ReadResponse, &'static str> {
        let mut value: serde_json::Value =
            serde_json::from_slice(body).map_err(|_| "DECODING_FAILED")?;
        let object = value.as_object_mut().ok_or("DECODING_FAILED")?;
        if object.contains_key("error") {
            return Err("PROVIDER_FAILED");
        }
        let paging = object.remove("paging");
        let data = object.remove("data").unwrap_or(value);
        Ok(ReadResponse { data, paging })
    }

    /// Create a request with an optional cursor.
    pub fn plan(
        operation: ReadOperation,
        id: &str,
        cursor: Option<&str>,
    ) -> Result<ReadRequest, &'static str> {
        if id.is_empty()
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        {
            return Err("invalid identifier");
        }
        if cursor.is_some_and(|c| !noko_plugin_instagram_core::safe_cursor(c)) {
            return Err("invalid cursor");
        }
        let edge = match operation {
            ReadOperation::Account => "",
            ReadOperation::Media => "/media",
            ReadOperation::Comments => "/comments",
            ReadOperation::Insights => "/insights",
            ReadOperation::Stories => "/stories",
            ReadOperation::OEmbed => "/oembed",
            ReadOperation::Hashtags => "/recent_media",
            ReadOperation::Mentions => "/mentioned_media",
            ReadOperation::Shopping => "/product_tags",
            ReadOperation::Messaging => "/conversations",
        };
        let mut path = format!("{id}{edge}");
        if let Some(cursor) = cursor {
            let query = url::form_urlencoded::Serializer::new(String::new())
                .append_pair("after", cursor)
                .finish();
            path.push('?');
            path.push_str(&query);
        }
        Ok(ReadRequest { path })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn read_plans_validate_boundaries() {
        assert_eq!(
            ReaderService::plan(ReadOperation::Media, "123", Some("abc_="))
                .unwrap()
                .path,
            "123/media?after=abc_%3D"
        );
        assert!(ReaderService::plan(ReadOperation::Media, "../x", None).is_err());
        assert!(ReaderService::plan(ReadOperation::Media, "123", Some("a/b")).is_err());
        assert!(ReadOperation::parse("publish").is_none());
    }

    #[test]
    fn preserves_paging_and_singleton_responses() {
        let collection =
            ReaderService::decode(br#"{"data":[{"id":"1"}],"paging":{"cursors":{"after":"abc"}}}"#)
                .unwrap();
        assert_eq!(collection.data, serde_json::json!([{"id":"1"}]));
        assert_eq!(
            collection.paging,
            Some(serde_json::json!({"cursors":{"after":"abc"}}))
        );
        let singleton = ReaderService::decode(br#"{"id":"1"}"#).unwrap();
        assert_eq!(singleton.data, serde_json::json!({"id":"1"}));
        assert_eq!(singleton.paging, None);
        assert_eq!(
            ReaderService::decode(br#"{"error":{"message":"denied"}}"#),
            Err("PROVIDER_FAILED")
        );
        assert_eq!(ReaderService::decode(b"[]"), Err("DECODING_FAILED"));
    }
}
