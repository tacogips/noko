//! Planned provider fields and response-local author, media, and reference projection.

use std::{
    borrow::Cow,
    collections::{HashMap, HashSet},
};

use serde_json::{Map, Value, json};

const MAX_DECLARATIONS: usize = 100;
const MAX_REFERENCE_DEPTH: u8 = 2;
const MAX_REFERENCE_PROJECTIONS: usize = 256;
// The same provider include may be projected many times. Account for copied
// payload text across the page before duplicating reference aliases.
const MAX_PROJECTED_TEXT_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct PostFields {
    pub(crate) text: bool,
    pub(crate) author: bool,
    pub(crate) media: bool,
    pub(crate) references: bool,
    pub(crate) created_at: bool,
    pub(crate) metrics: bool,
    pub(crate) promotion_status: bool,
    pub(crate) url_entities: bool,
    pub(crate) omit_author_expansion: bool,
}

impl PostFields {
    pub(crate) fn any(self) -> bool {
        self.text
            || self.author
            || self.media
            || self.references
            || self.created_at
            || self.metrics
            || self.promotion_status
            || self.url_entities
    }

    pub(crate) fn query(self) -> Vec<(&'static str, Cow<'static, str>)> {
        let mut fields = Vec::new();
        let mut expansions = Vec::new();
        if self.media {
            fields.push("attachments");
        }
        if self.author {
            fields.push("author_id");
        }
        if self.author && !self.omit_author_expansion {
            expansions.push("author_id");
        }
        if self.media {
            expansions.push("attachments.media_keys");
        }
        if self.created_at {
            fields.push("created_at");
        }
        if self.url_entities {
            fields.push("entities");
        }
        if self.text || self.url_entities {
            fields.push("note_tweet");
        }
        if self.metrics {
            fields.push("public_metrics");
        }
        if self.references {
            fields.push("referenced_tweets");
            expansions.push("referenced_tweets.id");
        }
        let mut query = Vec::new();
        if !fields.is_empty() {
            query.push(("tweet.fields", Cow::Owned(fields.join(","))));
        }
        if !expansions.is_empty() {
            query.push(("expansions", Cow::Owned(expansions.join(","))));
        }
        if self.media {
            query.push((
                "media.fields",
                Cow::Borrowed("alt_text,duration_ms,height,media_key,preview_image_url,type,url,variants,width"),
            ));
        }
        if self.author && !self.omit_author_expansion {
            query.push(("user.fields", Cow::Borrowed("id,name,username")));
        }
        query
    }
}

pub(crate) fn is_promoted(post: &Value) -> bool {
    has_activity_metrics(&post["promoted_metrics"])
}

fn has_activity_metrics(metrics: &Value) -> bool {
    metrics.as_object().is_some_and(|metrics| {
        metrics.values().any(|metric| match metric {
            Value::Number(number) if number.is_i64() => number.as_i64().is_some_and(|n| n >= 0),
            Value::Number(_) => true,
            _ => false,
        })
    })
}

fn promotion_status(post: &Value) -> &'static str {
    if is_promoted(post) {
        "PROMOTED"
    } else if has_activity_metrics(&post["organic_metrics"]) {
        "NOT_PROMOTED"
    } else {
        "UNKNOWN"
    }
}

fn project_metrics(post: &Value) -> Value {
    let public = &post["public_metrics"];
    let count = |key| public[key].as_u64();
    let impressions = count("impression_count")
        .or_else(|| {
            post.pointer("/organic_metrics/impression_count")
                .and_then(Value::as_u64)
        })
        .or_else(|| {
            post.pointer("/promoted_metrics/impression_count")
                .and_then(Value::as_u64)
        });
    json!({
        "impressionCount": impressions,
        "likeCount": count("like_count"),
        "replyCount": count("reply_count"),
        "repostCount": count("repost_count").or_else(|| count("retweet_count")),
        "quoteCount": count("quote_count"),
        "bookmarkCount": count("bookmark_count"),
    })
}

fn note_post(post: &Value) -> &Value {
    post.get("note_tweet")
        .or_else(|| post.get("note_post"))
        .unwrap_or(&Value::Null)
}

pub(crate) struct PostContext<'a> {
    fields: PostFields,
    posts: HashMap<&'a str, &'a Value>,
    authors: HashMap<&'a str, &'a Value>,
    media: HashMap<&'a str, &'a Value>,
    references_left: usize,
    text_bytes_left: usize,
}

impl<'a> PostContext<'a> {
    pub(crate) fn new(posts: &'a [Value], includes: Option<&'a Value>, fields: PostFields) -> Self {
        let included = |key| {
            includes
                .and_then(|object| object.get(key))
                .and_then(Value::as_array)
                .map_or(&[][..], Vec::as_slice)
        };
        Self {
            fields,
            posts: if fields.references {
                let related = if includes.is_some_and(|object| object.get("tweets").is_some()) {
                    included("tweets")
                } else {
                    included("posts")
                };
                index(posts.iter().chain(related), "id", valid_id)
            } else {
                HashMap::new()
            },
            authors: if fields.author {
                index(included("users"), "id", valid_id)
            } else {
                HashMap::new()
            },
            media: if fields.media {
                index(included("media"), "media_key", valid_media_key)
            } else {
                HashMap::new()
            },
            references_left: MAX_REFERENCE_PROJECTIONS,
            text_bytes_left: MAX_PROJECTED_TEXT_BYTES,
        }
    }

    pub(crate) fn project(&mut self, post: &Value) -> Result<Value, &'static str> {
        self.project_post(post, MAX_REFERENCE_DEPTH, None)
    }

    fn reserve_text(&mut self, size: usize) -> Result<(), &'static str> {
        self.text_bytes_left = self
            .text_bytes_left
            .checked_sub(size)
            .ok_or("post projection exceeds its text budget")?;
        Ok(())
    }

    fn project_post(
        &mut self,
        post: &Value,
        depth: u8,
        relation: Option<&str>,
    ) -> Result<Value, &'static str> {
        let mut projected = Map::new();
        if let Some(id) = post.get("id").and_then(Value::as_str) {
            projected.insert("id".into(), json!(id));
        }
        if let Some(text) = note_post(post)
            .get("text")
            .and_then(Value::as_str)
            .filter(|text| !text.trim().is_empty())
            .or_else(|| post.get("text").and_then(Value::as_str))
        {
            self.reserve_text(text.len())?;
            projected.insert("text".into(), json!(text));
        }
        if let Some(relation) = relation {
            projected.insert("relation".into(), json!(relation));
        }
        if self.fields.created_at {
            let created = post
                .get("created_at")
                .and_then(Value::as_str)
                .filter(|value| value.len() <= 64);
            projected.insert("createdAt".into(), json!(created));
        }
        if self.fields.metrics {
            projected.insert("metrics".into(), project_metrics(post));
        }
        if self.fields.promotion_status {
            projected.insert("promotionStatus".into(), json!(promotion_status(post)));
        }
        if self.fields.url_entities {
            projected.insert("urlEntities".into(), self.project_urls(post)?);
        }
        if self.fields.author {
            let author = post
                .get("author_id")
                .and_then(Value::as_str)
                .and_then(|id| self.authors.get(id).copied())
                .and_then(project_author);
            projected.insert("author".into(), author.unwrap_or(Value::Null));
        }
        if self.fields.media {
            self.project_media(post, &mut projected)?;
        }
        if self.fields.references {
            self.project_references(post, depth, &mut projected)?;
        }
        Ok(Value::Object(projected))
    }

    fn project_urls(&mut self, post: &Value) -> Result<Value, &'static str> {
        let origins = [
            ("entities", post.pointer("/entities/urls")),
            (
                "note_tweet.entities",
                note_post(post).pointer("/entities/urls"),
            ),
        ];
        let mut seen = HashSet::new();
        let mut projected = Vec::new();
        for (source, urls) in origins {
            let Some(rows) = urls.and_then(Value::as_array) else {
                continue;
            };
            for row in rows.iter().take(MAX_DECLARATIONS) {
                let Some(url) = metadata_url(row.get("url")) else {
                    continue;
                };
                let expanded = metadata_url(row.get("expanded_url"));
                let display = bounded_text(row.get("display_url"), 2048);
                if seen.insert((source, url, expanded, display)) {
                    let size =
                        url.len() + expanded.map_or(0, str::len) + display.map_or(0, str::len);
                    self.reserve_text(size)?;
                    projected.push(json!({"url":url,"expandedUrl":expanded,"displayUrl":display,"source":source}));
                }
            }
        }
        Ok(Value::Array(projected))
    }

    fn project_media(
        &mut self,
        post: &Value,
        projected: &mut Map<String, Value>,
    ) -> Result<(), &'static str> {
        let attachments = post.get("attachments");
        let (items, mut complete) =
            declarations(attachments.and_then(|value| value.get("media_keys")));
        complete &= attachments.is_none_or(Value::is_object);
        let mut availability = Vec::new();
        let mut assets = Vec::new();
        let mut seen = HashSet::new();
        for item in items {
            let Some(key) = item.as_str().filter(|key| valid_media_key(key)) else {
                complete = false;
                continue;
            };
            if !seen.insert(key) {
                continue;
            }
            let (status, reason) = match self.media.get(key).copied() {
                None => ("unknown", "missing"),
                Some(media) => {
                    if let Some(asset) = media_asset(media) {
                        self.reserve_text(asset.source.len() + asset.preview.map_or(0, str::len))?;
                        assets.push(asset.project());
                        ("available", "returned")
                    } else {
                        ("unknown", "unsupported")
                    }
                }
            };
            complete &= status == "available";
            availability.push(json!({"mediaKey":key, "status":status, "reason":reason}));
        }
        projected.insert(
            "media".into(),
            if assets.is_empty() {
                Value::Null
            } else {
                json!(assets)
            },
        );
        projected.insert("mediaAvailability".into(), json!(availability));
        projected.insert("mediaCoverageComplete".into(), json!(complete));
        Ok(())
    }

    fn project_references(
        &mut self,
        post: &Value,
        depth: u8,
        projected: &mut Map<String, Value>,
    ) -> Result<(), &'static str> {
        let related = post
            .get("referenced_tweets")
            .or_else(|| post.get("referenced_posts"));
        let (items, mut complete) = declarations(related);
        let mut availability = Vec::new();
        let mut references = Vec::new();
        let mut returned = Vec::new();
        let mut seen = HashSet::new();
        for item in items {
            let Some((id, relation)) = declared_reference(item) else {
                complete = false;
                continue;
            };
            if !seen.insert((id, relation)) {
                continue;
            }
            references.push(json!({"id":id, "relation":relation}));
            let (status, reason) = if depth == 0 {
                ("unknown", "depth-limit")
            } else {
                match self.posts.get(id).copied() {
                    None => ("unknown", "missing"),
                    Some(post) if self.references_left == 0 || is_promoted(post) => {
                        ("unknown", "filtered")
                    }
                    Some(post) => {
                        self.references_left -= 1;
                        returned.push(self.project_post(post, depth - 1, Some(relation))?);
                        ("available", "returned")
                    }
                }
            };
            complete &= status == "available";
            availability
                .push(json!({"postId":id, "relation":relation, "status":status, "reason":reason}));
        }
        if depth != 0 {
            for (field, relation) in [
                ("quote", "quoted"),
                ("replyTo", "replied_to"),
                ("repost", "retweeted"),
            ] {
                projected.insert(
                    field.into(),
                    returned
                        .iter()
                        .find(|post| post["relation"] == relation)
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            projected.insert("references".into(), json!(references));
            if depth == MAX_REFERENCE_DEPTH {
                projected.insert(
                    "referencedPosts".into(),
                    if returned.is_empty() {
                        Value::Null
                    } else {
                        Value::Array(returned)
                    },
                );
            }
        }
        projected.insert("referenceAvailability".into(), json!(availability));
        projected.insert("referenceCoverageComplete".into(), json!(complete));
        Ok(())
    }
}

fn index<'a>(
    rows: impl IntoIterator<Item = &'a Value>,
    key: &str,
    valid: impl Fn(&str) -> bool,
) -> HashMap<&'a str, &'a Value> {
    let mut index = HashMap::new();
    for row in rows {
        if let Some(id) = row.get(key).and_then(Value::as_str).filter(|id| valid(id)) {
            index.entry(id).or_insert(row);
        }
    }
    index
}

fn declarations(value: Option<&Value>) -> (&[Value], bool) {
    match value {
        None => (&[], true),
        Some(Value::Array(items)) => (
            &items[..items.len().min(MAX_DECLARATIONS)],
            items.len() <= MAX_DECLARATIONS,
        ),
        Some(_) => (&[], false),
    }
}

pub(crate) fn valid_id(id: &str) -> bool {
    (1..=32).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_digit())
}

fn bounded_text(value: Option<&Value>, limit: usize) -> Option<&str> {
    value?
        .as_str()
        .filter(|text| (1..=limit).contains(&text.len()) && !text.chars().any(char::is_control))
}

fn metadata_url(value: Option<&Value>) -> Option<&str> {
    let text = bounded_text(value, 8192).filter(|text| !text.chars().any(char::is_whitespace))?;
    let (_, tail) = text.split_once("://")?;
    let authority = tail.split(['/', '?', '#']).next()?;
    if text.contains('\\') || authority.is_empty() || authority.contains('@') {
        return None;
    }
    let url = url::Url::parse(text).ok()?;
    (matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then_some(text)
}

fn valid_media_key(key: &str) -> bool {
    (1..=128).contains(&key.len())
        && key
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}

fn declared_reference(value: &Value) -> Option<(&str, &str)> {
    let id = value.get("id")?.as_str().filter(|id| valid_id(id))?;
    let relation = value.get("type")?.as_str()?;
    matches!(relation, "quoted" | "replied_to" | "retweeted").then_some((id, relation))
}

fn project_author(row: &Value) -> Option<Value> {
    let id = row.get("id")?.as_str()?;
    let username = row.get("username")?.as_str().filter(|username| {
        (1..=15).contains(&username.len())
            && username
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
    })?;
    let name = row
        .get("name")
        .and_then(Value::as_str)
        .filter(|name| name.len() <= 512);
    Some(json!({"id":id, "username":username, "name":name}))
}

fn safe_media_url(value: &Value) -> Option<&str> {
    let value = value.as_str().filter(|value| value.len() <= 8_192)?;
    let url = url::Url::parse(value).ok()?;
    (url.scheme() == "https"
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none())
    .then_some(value)
}

struct MediaAsset<'a> {
    kind: &'a str,
    content_type: &'static str,
    source: &'a str,
    preview: Option<&'a str>,
}

impl MediaAsset<'_> {
    fn project(&self) -> Value {
        json!({
            "kind":self.kind,
            "contentType":self.content_type,
            "sourceUrl":self.source,
            "previewImageUrl":self.preview,
            "localFilePath":null
        })
    }
}

fn media_asset(media: &Value) -> Option<MediaAsset<'_>> {
    let kind = media.get("type")?.as_str()?;
    let (content_type, source) = match kind {
        "photo" => {
            let source = safe_media_url(media.get("url")?)?;
            let url = url::Url::parse(source).ok()?;
            let image_type = if url.path().to_ascii_lowercase().ends_with(".png") {
                "image/png"
            } else {
                "image/jpeg"
            };
            (image_type, source)
        }
        "video" | "animated_gif" => {
            let variants = media.get("variants")?.as_array()?;
            let source = variants
                .iter()
                .filter_map(|variant| {
                    (variant.get("content_type")?.as_str()? == "video/mp4").then_some(())?;
                    let source = safe_media_url(variant.get("url")?)?;
                    let bitrate = variant
                        .get("bit_rate")
                        .and_then(Value::as_u64)
                        .unwrap_or_default();
                    Some((bitrate, source))
                })
                .max_by_key(|(bitrate, _)| *bitrate)?
                .1;
            ("video/mp4", source)
        }
        _ => return None,
    };
    Some(MediaAsset {
        kind,
        content_type,
        source,
        preview: media.get("preview_image_url").and_then(safe_media_url),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projects_public_metrics_and_promotion_with_present_zero_and_missing_values() {
        let rows = [
            json!({
                "id":"901","text":"synthetic","created_at":"2026-06-23T03:15:00Z",
                "public_metrics":{"impression_count":0,"like_count":12,"reply_count":0,
                    "repost_count":5,"quote_count":3,"bookmark_count":0,"ignored_count":55},
                "note_post":{"text":"invented longer text"},
                "referenced_posts":[{"id":"902","type":"quoted"}]
            }),
            json!({
                "id":"903","public_metrics":{"retweet_count":0},"organic_metrics":{"impression_count":23},
                "promoted_metrics":{"impression_count":25}
            }),
        ];
        let includes = json!({"posts":[{
            "id":"902","text":"invented quote","created_at":"2026-06-23T01:15:00Z",
            "organic_metrics":{"impression_count":0}
        }]});
        let fields = PostFields {
            metrics: true,
            promotion_status: true,
            references: true,
            created_at: true,
            ..PostFields::default()
        };
        assert!(fields.query().iter().any(|(key, value)| {
            *key == "tweet.fields" && value.split(',').any(|field| field == "public_metrics")
        }));
        let mut context = PostContext::new(&rows, Some(&includes), fields);
        let root = context.project(&rows[0]).unwrap();
        assert_eq!(root["createdAt"], "2026-06-23T03:15:00Z");
        assert_eq!(root["text"], "invented longer text");
        assert_eq!(root["promotionStatus"], "UNKNOWN");
        assert_eq!(
            root["metrics"],
            json!({
                "impressionCount":0,"likeCount":12,"replyCount":0,
                "repostCount":5,"quoteCount":3,"bookmarkCount":0
            })
        );
        assert_eq!(root["quote"]["promotionStatus"], "NOT_PROMOTED");
        assert_eq!(root["quote"]["metrics"]["impressionCount"], 0);
        assert!(root["quote"]["metrics"]["likeCount"].is_null());
        let promoted = context.project(&rows[1]).unwrap();
        assert_eq!(promoted["promotionStatus"], "PROMOTED");
        assert_eq!(promoted["metrics"]["impressionCount"], 23);
        assert_eq!(promoted["metrics"]["repostCount"], 0);
        assert!(promoted["metrics"]["replyCount"].is_null());
    }

    #[test]
    fn malformed_and_oversized_declarations_are_incomplete_and_bounded() {
        let media_keys: Vec<_> = (0..101).map(|index| format!("key_{index}")).collect();
        let post = json!({
            "id": "901",
            "attachments": {"media_keys": media_keys},
            "referenced_tweets": [
                {"id":"904","type":"quoted"},
                {"id":"904","type":"quoted"},
                {"id":"905","type":"bad_type"},
                {"id":"bad_id","type":"replied_to"},
                19
            ]
        });
        let mut context = PostContext::new(
            std::slice::from_ref(&post),
            None,
            PostFields {
                media: true,
                references: true,
                ..PostFields::default()
            },
        );
        let result = context.project(&post).unwrap();
        let media = result["mediaAvailability"].as_array().unwrap();
        assert_eq!(media.len(), MAX_DECLARATIONS);
        assert_eq!(media.last().unwrap()["mediaKey"], "key_99");
        assert_eq!(result["mediaCoverageComplete"], false);
        assert_eq!(result["referenceCoverageComplete"], false);
        assert_eq!(
            result["referenceAvailability"],
            json!([
                {"postId":"904","relation":"quoted","status":"unknown","reason":"missing"}
            ])
        );
    }

    #[test]
    fn repeated_provider_text_uses_the_same_projection_budget() {
        let post = json!({
            "id": "901",
            "text": "invented",
            "referenced_tweets": [{"id":"901","type":"quoted"}],
        });
        let mut context = PostContext::new(
            std::slice::from_ref(&post),
            None,
            PostFields {
                text: true,
                references: true,
                ..PostFields::default()
            },
        );
        context.text_bytes_left = 20;
        assert_eq!(
            context.project(&post),
            Err("post projection exceeds its text budget")
        );
    }
}
