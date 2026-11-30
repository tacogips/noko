//! Exact, ordered batch lookup and response-local post availability.

use std::collections::{HashMap, HashSet};

use noko_plugin_x_core::auth::encode_request_query;
use serde::Serialize;
use serde_json::{Map, Value};

use crate::{
    post_availability::{PostAvailability, has_exact_absence, lookup_availability},
    post_details::{PostContext, PostFields, is_promoted},
    recent_search::PageInfo,
};

/// X API endpoint for one batch of exact post IDs.
pub const POST_LOOKUP_PATH: &str = "/2/tweets";

/// Validated post IDs in first-request order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PostLookupRequest {
    ids: Vec<String>,
    pub(crate) fields: PostFields,
    strict_roots: bool,
}

impl PostLookupRequest {
    pub(crate) fn from_arguments(arguments: &Map<String, Value>) -> Result<Self, &'static str> {
        if arguments.keys().any(|name| name != "ids") {
            return Err("unsupported posts argument");
        }
        let ids = arguments
            .get("ids")
            .and_then(Value::as_array)
            .filter(|ids| (1..=100).contains(&ids.len()))
            .ok_or("posts.ids must contain 1 to 100 IDs")?;
        let mut unique = HashSet::new();
        let mut ordered = Vec::new();
        for id in ids {
            let id = if let Some(text) = id.as_str() {
                text.to_owned()
            } else if let Some(number) = id.as_u64() {
                number.to_string()
            } else {
                return Err("posts.ids must contain only post IDs");
            };
            if !(1..=19).contains(&id.len()) || !id.bytes().all(|byte| byte.is_ascii_digit()) {
                return Err("posts.ids must contain decimal post IDs");
            }
            if unique.insert(id.clone()) {
                ordered.push(id);
            }
        }
        Ok(Self {
            ids: ordered,
            fields: PostFields::default(),
            strict_roots: false,
        })
    }

    pub(crate) fn for_collection(ids: Vec<String>, fields: PostFields) -> Self {
        Self {
            ids,
            fields,
            strict_roots: true,
        }
    }

    pub(crate) fn accepts_collection_roots(&self, data: &[Value]) -> bool {
        if !self.strict_roots {
            return true;
        }
        let mut seen = HashSet::new();
        data.len() <= self.ids.len()
            && data.iter().all(|post| {
                post.get("id").and_then(Value::as_str).is_some_and(|id| {
                    seen.insert(id) && self.ids.iter().any(|requested| requested == id)
                })
            })
    }

    pub(crate) fn is_collection(&self) -> bool {
        self.strict_roots
    }

    pub(crate) fn allows_absent_data(&self, root: &Map<String, Value>) -> bool {
        !self.strict_roots || has_exact_absence(root.get("errors"), &self.ids)
    }

    /// Return the deduplicated IDs in first-request order.
    #[must_use]
    pub fn ids(&self) -> &[String] {
        &self.ids
    }

    /// Relative request URI. The shared executor binds it to an approved origin.
    #[must_use]
    pub fn request_target(&self) -> String {
        let ids = self.ids.join(",");
        let fields = self.fields.query();
        let mut parameters = vec![("ids", ids.as_str())];
        parameters.extend(fields.iter().map(|(name, value)| (*name, value.as_ref())));
        format!("{POST_LOOKUP_PATH}?{}", encode_request_query(&parameters))
    }
}

/// Posts and availability derived from one successful lookup response.
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PostLookupPage {
    /// Projected posts in first-request order.
    pub posts: Vec<Value>,
    /// Metadata for this single non-paginated batch.
    pub page_info: PageInfo,
    /// One response-local status for each unique requested ID.
    pub lookup_availability: Vec<PostAvailability>,
}

impl PostLookupPage {
    /// Discard unrequested posts and raw provider diagnostics.
    pub fn from_provider_payload(
        payload: Value,
        request: &PostLookupRequest,
    ) -> Result<Self, &'static str> {
        let root = payload
            .as_object()
            .ok_or("posts payload must be an object")?;
        let data = match root.get("data") {
            None | Some(Value::Null) if request.allows_absent_data(root) => &[][..],
            Some(Value::Array(posts)) => posts.as_slice(),
            _ => return Err("posts payload data must be an array"),
        };
        if !request.accepts_collection_roots(data) {
            return Err("provider lookup returned unrelated or duplicate roots");
        }
        let mut by_id = HashMap::new();
        for post in data {
            let Some(id) = post.get("id").and_then(Value::as_str) else {
                return Err("posts payload contains an invalid post ID");
            };
            by_id.entry(id).or_insert(post);
        }
        let mut context = request
            .fields
            .any()
            .then(|| PostContext::new(data, root.get("includes"), request.fields));
        let ordered: Vec<&Value> = if request.strict_roots {
            data.iter().collect()
        } else {
            request
                .ids()
                .iter()
                .filter_map(|id| by_id.get(id.as_str()).copied())
                .collect()
        };
        let posts: Vec<Value> = ordered
            .into_iter()
            .filter_map(|post| {
                if is_promoted(post) {
                    return None;
                }
                if let Some(context) = &mut context {
                    return Some(context.project(post));
                }
                let mut fields = Map::new();
                fields.insert("id".to_owned(), post["id"].clone());
                if let Some(text) = post["text"].as_str() {
                    fields.insert("text".to_owned(), Value::String(text.to_owned()));
                }
                Some(Ok(Value::Object(fields)))
            })
            .collect::<Result<_, _>>()?;
        let lookup_availability = lookup_availability(&payload, &posts, request.ids());
        let post_id = |post: &Value| post["id"].as_str().map(str::to_owned);
        let page_info = PageInfo {
            result_count: posts.len() as u64,
            next_token: None,
            previous_token: None,
            newest_id: posts.first().and_then(post_id),
            oldest_id: posts.last().and_then(post_id),
        };
        Ok(Self {
            posts,
            page_info,
            lookup_availability,
        })
    }
}
