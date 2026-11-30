//! Provider request bounds and aggregate projection for the following timeline.

use std::collections::{BTreeMap, HashSet};

use chrono::DateTime;
use noko_clock::InstantUtc;
use noko_plugin_x_core::auth::encode_request_query;
use serde_json::{Map, Value, json};

use crate::post_details::{PostFields, is_promoted, valid_id};

const AGGREGATE_BYTES: usize = 16 * 1024 * 1024;
const USER_FIELDS: &str = "id,name,username";
const TWEET_FIELDS: &str = "attachments,author_id,conversation_id,created_at,entities,in_reply_to_user_id,note_tweet,public_metrics,referenced_tweets";
const MEDIA_FIELDS: &str =
    "alt_text,duration_ms,height,media_key,preview_image_url,type,url,variants,width";
const EXPANSIONS: &str = "author_id,attachments.media_keys,referenced_tweets.id";

/// A validated following timeline query.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FollowingTimelineRequest {
    maximum: usize,
    users: usize,
    per_user: usize,
    include_promoted: bool,
    pub(crate) fields: PostFields,
}

impl FollowingTimelineRequest {
    pub(crate) fn from_arguments(arguments: &Map<String, Value>) -> Result<Self, &'static str> {
        if arguments.keys().any(|key| {
            !matches!(
                key.as_str(),
                "maxResults" | "maxUsers" | "maxResultsPerUser" | "includePromoted"
            )
        }) {
            return Err("unsupported followingTimeline argument");
        }
        let count = |name, default, min| {
            arguments.get(name).map_or(Ok(default), |value| {
                value
                    .as_u64()
                    .filter(|value| (min..=100).contains(value))
                    .map(|value| value as usize)
                    .ok_or("invalid followingTimeline bound")
            })
        };
        let include_promoted = arguments
            .get("includePromoted")
            .map_or(Ok(false), |value| {
                value
                    .as_bool()
                    .ok_or("invalid followingTimeline includePromoted option")
            })?;
        Ok(Self {
            maximum: count("maxResults", 10, 1)?,
            users: count("maxUsers", 25, 1)?,
            per_user: count("maxResultsPerUser", 10, 5)?,
            include_promoted,
            fields: PostFields {
                text: true,
                created_at: true,
                author: true,
                media: true,
                references: true,
                url_entities: true,
                metrics: true,
                promotion_status: true,
                ..PostFields::default()
            },
        })
    }

    pub(crate) fn account_target() -> String {
        target(crate::account_me::ACCOUNT_ME_PATH, &[("user.fields", "id")])
    }

    pub(crate) fn following_target(&self, id: &str) -> String {
        target(
            &format!("/2/users/{id}/following"),
            &[
                ("max_results", &self.users.to_string()),
                ("user.fields", USER_FIELDS),
            ],
        )
    }

    pub(crate) fn tweets_target(&self, id: &str) -> String {
        target(
            &format!("/2/users/{id}/tweets"),
            &[
                ("max_results", &self.per_user.to_string()),
                ("tweet.fields", TWEET_FIELDS),
                ("expansions", EXPANSIONS),
                ("media.fields", MEDIA_FIELDS),
                ("user.fields", USER_FIELDS),
            ],
        )
    }

    pub(crate) fn users_from_payload(&self, payload: Value) -> Result<Vec<String>, &'static str> {
        let rows = provider_rows(payload)?.0;
        if rows.len() > 100 {
            return Err("provider following list exceeds its bound");
        }
        let mut seen = HashSet::new();
        let mut users = Vec::new();
        for row in rows {
            let id = provider_id(&row).ok_or("invalid provider followed user ID")?;
            if seen.insert(id.to_owned()) && users.len() < self.users {
                users.push(id.to_owned());
            }
        }
        Ok(users)
    }
}

fn target(path: &str, query: &[(&str, &str)]) -> String {
    format!("{path}?{}", encode_request_query(query))
}

pub(crate) fn authenticated_id(payload: Value) -> Result<String, &'static str> {
    if payload
        .get("errors")
        .is_some_and(|errors| !errors.as_array().is_some_and(Vec::is_empty))
    {
        return Err("invalid authenticated user identity");
    }
    payload
        .get("data")
        .and_then(provider_id)
        .map(str::to_owned)
        .ok_or("invalid authenticated user identity")
}

fn provider_id(row: &Value) -> Option<&str> {
    row.get("id")
        .and_then(Value::as_str)
        .filter(|id| valid_id(id))
}

fn provider_rows(payload: Value) -> Result<(Vec<Value>, Option<Value>), &'static str> {
    let Value::Object(mut payload) = payload else {
        return Err("invalid followingTimeline provider page");
    };
    if payload
        .get("errors")
        .is_some_and(|errors| !errors.as_array().is_some_and(Vec::is_empty))
    {
        return Err("invalid followingTimeline provider page");
    }
    let meta = match payload.get("meta") {
        None | Some(Value::Null) => None,
        Some(Value::Object(meta)) => Some(meta),
        _ => return Err("invalid followingTimeline provider page"),
    };
    let count = meta
        .and_then(|meta| meta.get("result_count"))
        .map(|count| {
            count
                .as_u64()
                .ok_or("invalid followingTimeline provider count")
        })
        .transpose()?;
    let rows = match payload.remove("data") {
        Some(Value::Array(rows)) => rows,
        None | Some(Value::Null) if count == Some(0) => Vec::new(),
        _ => return Err("invalid followingTimeline provider page"),
    };
    if count.is_some_and(|count| count != rows.len() as u64) {
        return Err("invalid followingTimeline provider count");
    }
    Ok((rows, payload.remove("includes")))
}

#[derive(Default)]
pub(crate) struct TimelineBuffer {
    bytes: usize,
    posts: Vec<(Option<InstantUtc>, Value)>,
    included_users: BTreeMap<String, Value>,
    included_media: BTreeMap<String, Value>,
    included_tweets: BTreeMap<String, Value>,
}

impl TimelineBuffer {
    pub(crate) fn append(
        &mut self,
        request: &FollowingTimelineRequest,
        payload: Value,
    ) -> Result<(), &'static str> {
        self.bytes += serde_json::to_vec(&payload)
            .map_err(|_| "invalid followingTimeline provider page")?
            .len();
        if self.bytes > AGGREGATE_BYTES {
            return Err("followingTimeline aggregate exceeds its byte bound");
        }
        let (rows, includes) = provider_rows(payload)?;
        if rows.len() > request.per_user {
            return Err("provider user timeline exceeds its row bound");
        }
        for post in rows {
            if provider_id(&post).is_none() || !post.get("text").is_some_and(Value::is_string) {
                return Err("invalid followingTimeline post");
            }
            let created = match post.get("created_at") {
                None | Some(Value::Null) => None,
                Some(Value::String(value)) if value.len() <= 64 => Some(
                    DateTime::parse_from_rfc3339(value)
                        .map_err(|_| "invalid followingTimeline post time")?
                        .to_utc(),
                ),
                _ => return Err("invalid followingTimeline post time"),
            };
            self.posts.push((created, post));
        }
        if let Some(includes) = includes.filter(|includes| !includes.is_null()) {
            let Value::Object(mut includes) = includes else {
                return Err("invalid followingTimeline includes");
            };
            merge(&mut self.included_users, includes.remove("users"), "id")?;
            merge(
                &mut self.included_media,
                includes.remove("media"),
                "media_key",
            )?;
            merge(&mut self.included_tweets, includes.remove("tweets"), "id")?;
            merge(&mut self.included_tweets, includes.remove("posts"), "id")?;
        }
        Ok(())
    }

    pub(crate) fn into_payload(mut self, request: &FollowingTimelineRequest) -> Value {
        self.posts
            .sort_by_key(|(created, _)| std::cmp::Reverse(*created));
        self.posts.truncate(request.maximum);
        let count = self.posts.len();
        let rows = self
            .posts
            .into_iter()
            .map(|(_, post)| post)
            .filter(|post| request.include_promoted || !is_promoted(post))
            .collect::<Vec<_>>();
        let mut root = Map::new();
        root.insert("data".into(), Value::Array(rows));
        root.insert("meta".into(), json!({"result_count":count}));
        let buckets = [
            ("users", self.included_users),
            ("media", self.included_media),
            ("tweets", self.included_tweets),
        ];
        root.insert(
            "includes".into(),
            Value::Object(
                buckets
                    .into_iter()
                    .map(|(key, rows)| (key.to_owned(), Value::Array(rows.into_values().collect())))
                    .collect(),
            ),
        );
        Value::Object(root)
    }
}

fn merge(
    stored: &mut BTreeMap<String, Value>,
    rows: Option<Value>,
    key: &'static str,
) -> Result<(), &'static str> {
    let Some(rows) = rows else {
        return Ok(());
    };
    let Value::Array(rows) = rows else {
        return Err("invalid followingTimeline includes");
    };
    for row in rows {
        let id = row
            .get(key)
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty() && id.len() <= 256)
            .ok_or("invalid followingTimeline includes")?
            .to_owned();
        stored.insert(id, row);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn individually_bounded_timeline_shards_cannot_exceed_aggregate_budget() {
        let request = FollowingTimelineRequest::from_arguments(&Map::new()).unwrap();
        let mut buffer = TimelineBuffer::default();
        let shard = || json!({"data":[{"id":"60","text":"a".repeat(6 * 1024 * 1024)}]});
        assert!(buffer.append(&request, shard()).is_ok());
        assert!(buffer.append(&request, shard()).is_ok());
        assert_eq!(
            buffer.append(&request, shard()),
            Err("followingTimeline aggregate exceeds its byte bound")
        );
        assert_eq!(buffer.posts.len(), 2);
    }
}
