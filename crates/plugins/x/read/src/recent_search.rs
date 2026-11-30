//! Request planning and pagination projection for recent post search.

pub mod execute;

use std::borrow::Cow;

use noko_plugin_x_core::auth::encode_request_query;
use serde::Serialize;
use serde_json::{Map, Value};

use crate::post_details::{PostContext, PostFields};

/// Provider path for recent post search.
pub const RECENT_SEARCH_PATH: &str = "/2/tweets/search/recent";

/// A validated request for one page of recent posts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecentSearchRequest {
    query: String,
    max_results: u64,
    since_id: Option<String>,
    next_token: Option<String>,
    start_time: Option<String>,
    end_time: Option<String>,
    primary_only: bool,
    pub(crate) fields: PostFields,
}

impl RecentSearchRequest {
    pub(crate) fn from_arguments(arguments: &Map<String, Value>) -> Result<Self, &'static str> {
        Self::parse(arguments)
    }

    pub(crate) fn for_collection(
        arguments: &Map<String, Value>,
        fields: PostFields,
    ) -> Result<Self, &'static str> {
        let mut request = Self::parse(arguments)?;
        request.next_token = arguments
            .get("nextToken")
            .and_then(Value::as_str)
            .map(str::to_owned);
        request.fields = fields;
        request.primary_only = true;
        Ok(request)
    }

    pub(crate) const fn is_collection(&self) -> bool {
        self.primary_only
    }

    fn parse(arguments: &Map<String, Value>) -> Result<Self, &'static str> {
        const ALLOWED: &[&str] = &[
            "query",
            "maxResults",
            "sinceId",
            "nextToken",
            "startTime",
            "endTime",
        ];
        if arguments.keys().any(|key| !ALLOWED.contains(&key.as_str())) {
            return Err("unsupported searchPosts argument");
        }
        let query = arguments
            .get("query")
            .and_then(Value::as_str)
            .filter(|query| !query.trim().is_empty())
            .ok_or("searchPosts.query must be a nonempty string")?;
        let max_results = match arguments.get("maxResults") {
            None => 10,
            Some(value) => value
                .as_u64()
                .filter(|count| (10..=100).contains(count))
                .ok_or("searchPosts.maxResults must be an integer from 10 to 100")?,
        };
        let text = |key, error| match arguments.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(value)) => {
                let value = value.trim();
                Ok((!value.is_empty()).then(|| value.to_owned()))
            }
            _ => Err(error),
        };
        Ok(Self {
            query: query.to_owned(),
            max_results,
            since_id: text("sinceId", "searchPosts.sinceId must be a string or null")?,
            next_token: text(
                "nextToken",
                "searchPosts.nextToken must be a string or null",
            )?,
            start_time: text(
                "startTime",
                "searchPosts.startTime must be a string or null",
            )?,
            end_time: text("endTime", "searchPosts.endTime must be a string or null")?,
            primary_only: false,
            fields: PostFields::default(),
        })
    }

    pub(crate) fn project_payload(&self, payload: Value) -> Result<RecentSearchPage, &'static str> {
        if self.primary_only {
            validate_collection_payload(&payload)?;
        }
        RecentSearchPage::from_provider_payload_with_fields(payload, self.fields)
    }

    /// Raw, decoded query pairs suitable for OAuth signing.
    #[must_use]
    pub fn query_parameters(&self) -> Vec<(&'static str, Cow<'_, str>)> {
        let mut parameters = vec![
            ("query", Cow::Borrowed(self.query.as_str())),
            ("max_results", Cow::Owned(self.max_results.to_string())),
        ];
        let start_time = if self.since_id.is_none() {
            self.start_time.as_deref()
        } else {
            None
        };
        for (name, value) in [
            ("since_id", self.since_id.as_deref()),
            ("start_time", start_time),
            ("end_time", self.end_time.as_deref()),
            ("next_token", self.next_token.as_deref()),
        ] {
            if let Some(value) = value {
                parameters.push((name, Cow::Borrowed(value)));
            }
        }
        parameters.extend(self.fields.query());
        parameters
    }

    /// Relative HTTP request target with each query component encoded once.
    #[must_use]
    pub fn request_target(&self) -> String {
        let parameters = self.query_parameters();
        let decoded: Vec<_> = parameters
            .iter()
            .map(|(name, value)| (*name, value.as_ref()))
            .collect();
        format!("{RECENT_SEARCH_PATH}?{}", encode_request_query(&decoded))
    }
}

fn validate_collection_payload(payload: &Value) -> Result<(), &'static str> {
    let invalid = "invalid provider collection page";
    let root = payload.as_object().ok_or(invalid)?;
    let meta = root.get("meta").and_then(Value::as_object).ok_or(invalid)?;
    if root
        .get("errors")
        .is_some_and(|errors| !errors.as_array().is_some_and(Vec::is_empty))
        || meta
            .get("next_token")
            .is_some_and(|token| !token.is_null() && !token.is_string())
    {
        return Err(invalid);
    }
    let count = meta
        .get("result_count")
        .and_then(Value::as_u64)
        .ok_or(invalid)?;
    match root.get("data") {
        Some(Value::Array(rows)) if count == rows.len() as u64 => Ok(()),
        None | Some(Value::Null) if count == 0 => Ok(()),
        _ => Err(invalid),
    }
}

/// Pagination metadata exposed for a recent-search page.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PageInfo {
    /// Provider result count, or the number of returned posts.
    pub result_count: u64,
    /// Opaque provider cursor. Always serialized, including on terminal pages.
    pub next_token: Option<String>,
    /// Opaque previous-page cursor, when supplied.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous_token: Option<String>,
    /// ID of the first returned post, or the provider's watermark.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub newest_id: Option<String>,
    /// ID of the last returned post, or the provider's watermark.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub oldest_id: Option<String>,
}

/// Posts and stable pagination metadata, before further post projection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecentSearchPage {
    /// Provider post objects in response order.
    pub posts: Vec<Value>,
    /// Pagination metadata for the page.
    pub page_info: PageInfo,
}

impl RecentSearchPage {
    /// Project a successful provider payload into the reader's page shape.
    pub fn from_provider_payload(payload: Value) -> Result<Self, &'static str> {
        Self::from_provider_payload_with_fields(payload, PostFields::default())
    }

    pub(crate) fn from_provider_payload_with_fields(
        payload: Value,
        fields: PostFields,
    ) -> Result<Self, &'static str> {
        let Value::Object(mut root) = payload else {
            return Err("recent search payload must be an object");
        };
        let posts = match root.remove("data") {
            None | Some(Value::Null) => Vec::new(),
            Some(Value::Array(posts)) if posts.iter().all(Value::is_object) => posts,
            _ => return Err("recent search data must be an array of objects"),
        };
        let meta = match root.remove("meta") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(meta)) => meta,
            _ => return Err("recent search meta must be an object"),
        };
        let meta_text = |name| {
            meta.get(name)
                .and_then(Value::as_str)
                .filter(|text| !text.is_empty())
                .map(str::to_owned)
        };
        let post_id = |post: Option<&Value>| {
            post.and_then(|post| post.get("id"))
                .and_then(Value::as_str)
                .map(str::to_owned)
        };
        let result_count = meta
            .get("result_count")
            .and_then(|value| value.as_u64().or_else(|| value.as_str()?.parse().ok()))
            .unwrap_or(posts.len() as u64);
        let page_info = PageInfo {
            result_count,
            next_token: meta_text("next_token"),
            previous_token: meta_text("previous_token"),
            newest_id: post_id(posts.first()).or_else(|| meta_text("newest_id")),
            oldest_id: post_id(posts.last()).or_else(|| meta_text("oldest_id")),
        };
        let posts = if fields.any() {
            let mut context = PostContext::new(&posts, root.get("includes"), fields);
            posts
                .iter()
                .map(|post| context.project(post))
                .collect::<Result<_, _>>()?
        } else {
            posts
        };
        Ok(Self { posts, page_info })
    }
}
