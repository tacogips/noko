//! Validate proposed topics against fetched posts and produce the digest reply.

use std::{
    collections::{HashMap, HashSet},
    fmt::Write,
};

use noko_plugin_x_core::error::XError;
use serde_json::{Map, Value, json};

use super::{
    MAX_OUTPUT_BYTES, author_url, author_username, bounded_output, invalid, nonempty, post_url,
    upstream_payloads,
};

/// Keep only source IDs from the normalized upstream result and rebuild every metric and link.
pub fn validate_summary_output(input: &Value) -> Result<Value, XError> {
    let normalize = upstream_payloads(input).find(|payload| {
        payload.get("fetchWindow").is_some_and(Value::is_object)
            && payload.get("selectedPosts").is_some_and(Value::is_array)
            && nonempty(payload.get("maxFetchedPostId")).is_some()
    });
    let summary = upstream_payloads(input).find(|payload| {
        payload.get("topicDigests").is_some_and(Value::is_array)
            && payload
                .get("shouldSendTelegram")
                .is_some_and(Value::is_boolean)
    });

    let mut selected = HashMap::new();
    let mut selected_count = 0_usize;
    for post in object_rows(normalize, "selectedPosts") {
        selected_count += 1;
        if let Some(id) = nonempty(post.get("id"))
            && selected.insert(id, post).is_some()
        {
            return Err(invalid("Duplicate digest source post ID"));
        }
    }
    let mut topic_count: usize = 0;
    let mut output_bytes = 0;
    let mut topics = Vec::new();
    for topic in object_rows(summary, "topicDigests") {
        topic_count += 1;
        if let Some(topic) = validate_topic(topic, &selected)? {
            let bytes = serde_json::to_vec(&topic.value)
                .map_err(|_| invalid("Invalid digest topic output"))?;
            output_bytes += bytes.len();
            if output_bytes > MAX_OUTPUT_BYTES {
                return Err(invalid("Digest output exceeds its byte limit"));
            }
            topics.push(topic);
        }
    }
    topics.sort_by(|left, right| right.total_views.total_cmp(&left.total_views));

    let discarded_topics = topic_count - topics.len();
    let kept_sources: usize = topics.iter().map(|topic| topic.source_count).sum();
    let discarded = match summary
        .and_then(|payload| payload.get("discardedCount"))
        .and_then(Value::as_f64)
    {
        Some(previous) => finite_number(previous + discarded_topics as f64)?,
        None => {
            let selected =
                i64::try_from(selected_count).map_err(|_| invalid("Invalid digest counts"))?;
            let kept = i64::try_from(kept_sources).map_err(|_| invalid("Invalid digest counts"))?;
            json!(selected - kept)
        }
    };
    let invalid_sources: usize = topics.iter().map(|topic| topic.invalid_sources).sum();
    let mut reply = String::new();
    for (index, topic) in topics.iter().enumerate() {
        topic.append_reply(&mut reply, index)?;
        if reply.len() > MAX_OUTPUT_BYTES {
            return Err(invalid("Digest output exceeds its byte limit"));
        }
    }
    let send = !topics.is_empty();
    let max_id = normalize
        .and_then(|payload| nonempty(payload.get("maxFetchedPostId")))
        .or_else(|| summary.and_then(|payload| nonempty(payload.get("maxFetchedPostId"))))
        .unwrap_or("");
    bounded_output(json!({
        "status": "ok",
        "shouldSendTelegram": send,
        "maxFetchedPostId": max_id,
        "replyText": reply,
        "topicDigests": topics.into_iter().map(|topic| topic.value).collect::<Vec<_>>(),
        "discardedCount": discarded,
        "droppedInvalidTopicDigestCount": discarded_topics,
        "droppedInvalidSourcePostIdCount": invalid_sources,
        "when": {"should_send_telegram": send}
    }))
}

struct Topic {
    value: Value,
    total_views: f64,
    view_label: i64,
    author_count: usize,
    source_count: usize,
    invalid_sources: usize,
}

impl Topic {
    fn append_reply(&self, reply: &mut String, index: usize) -> Result<(), XError> {
        if index > 0 {
            reply.push('\n');
        }
        let field = |key| nonempty(self.value.get(key)).unwrap_or("");
        let users = rows(&self.value, "userLinks")
            .map(|user| {
                let handle = nonempty(user.get("handle")).unwrap_or("");
                let url = nonempty(user.get("url")).unwrap_or("");
                format!("{handle} {url}").trim().to_owned()
            })
            .collect::<Vec<_>>()
            .join(", ");
        let posts = rows(&self.value, "sourcePosts")
            .filter_map(|post| nonempty(post.get("postUrl")))
            .collect::<Vec<_>>()
            .join(" ");
        write!(
            reply,
            "{}. {} ({} views, {} users)\n{}\nUsers: {}\nPosts: {}",
            index + 1,
            field("topic"),
            self.view_label,
            self.author_count,
            field("summary"),
            users,
            posts
        )
        .map_err(|_| invalid("Invalid digest reply"))?;
        if let Some(article) = nonempty(self.value.get("articleUrl")) {
            write!(reply, "\nArticle: {article}").map_err(|_| invalid("Invalid digest reply"))?;
        }
        Ok(())
    }
}

fn validate_topic(
    topic: &Value,
    selected: &HashMap<&str, &Value>,
) -> Result<Option<Topic>, XError> {
    let mut source_ids = Vec::new();
    let mut seen_ids = HashSet::new();
    let mut posts = Vec::new();
    let mut invalid_sources = 0;
    let ids = topic.get("sourcePostIds").and_then(Value::as_array);
    let candidates = ids
        .into_iter()
        .flatten()
        .filter_map(|value| nonempty(Some(value)))
        .chain(ids.is_none().then(|| nonempty(topic.get("id"))).flatten());
    for id in candidates {
        let Some(post) = selected.get(id) else {
            invalid_sources += 1;
            continue;
        };
        if seen_ids.insert(id) {
            source_ids.push(id);
            posts.push(*post);
        }
    }
    let Some(&first) = posts.first() else {
        return Ok(None);
    };
    let count = source_ids.len();
    let mut authors = HashSet::new();
    let mut user_links = Vec::new();
    for post in &posts {
        let handle = author_username(post);
        if !handle.is_empty() && authors.insert(handle.to_lowercase()) && user_links.len() < 3 {
            user_links.push(json!({"handle":format!("@{handle}"),"url":author_url(post)}));
        }
    }
    let views = |post: &Value| {
        post.pointer("/metrics/impressionCount")
            .and_then(Value::as_f64)
    };
    let total_views: f64 = posts.iter().map(|post| views(post).unwrap_or(0.0)).sum();
    let view_label = view_label(total_views)?;
    posts.sort_by(|left, right| {
        views(right)
            .unwrap_or(-1.0)
            .total_cmp(&views(left).unwrap_or(-1.0))
    });
    let source_posts: Vec<_> = posts
        .iter()
        .take(3)
        .map(|post| {
            json!({
                "id": nonempty(post.get("id")).unwrap_or(""),
                "postUrl": post_url(post),
                "authorUrl": author_url(post),
                "viewCount": views(post)
            })
        })
        .collect();

    let author_count = authors.len();
    let summary = clean_text(topic.get("summary"));
    let mut value = json!({
        "topic": clean_text(topic.get("topic")).unwrap_or_else(|| "AI/business update".to_owned()),
        "reason": clean_text(topic.get("reason")).unwrap_or_else(|| "AI/business relevant".to_owned()),
        "totalViewCount": finite_number(total_views)?,
        "postUserCount": author_count,
        "summary": summary.or_else(|| clean_text(first.get("text"))).unwrap_or_default(),
        "userLinks": user_links,
        "sourcePosts": source_posts,
        "sourcePostIds": source_ids,
        "invalidSourcePostIdCount": invalid_sources
    });
    if let Some(article) = nonempty(topic.get("articleUrl")) {
        value["articleUrl"] = json!(article);
    }
    Ok(Some(Topic {
        value,
        total_views,
        view_label,
        author_count,
        source_count: count,
        invalid_sources,
    }))
}

fn view_label(value: f64) -> Result<i64, XError> {
    let upper_exclusive = -(i64::MIN as f64);
    (i64::MIN as f64..upper_exclusive)
        .contains(&value)
        .then_some(value as i64)
        .ok_or_else(|| invalid("Invalid digest view count"))
}

fn finite_number(value: f64) -> Result<Value, XError> {
    serde_json::Number::from_f64(value)
        .map(Value::Number)
        .ok_or_else(|| invalid("Invalid digest number"))
}

fn clean_text(value: Option<&Value>) -> Option<String> {
    let text = value?.as_str()?.trim();
    if text.is_empty() {
        return None;
    }
    Some(text.split_whitespace().collect::<Vec<_>>().join(" "))
}

fn object_rows<'a>(
    payload: Option<&'a Map<String, Value>>,
    key: &str,
) -> impl Iterator<Item = &'a Value> {
    payload
        .and_then(|payload| payload.get(key))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|value| value.is_object())
}

fn rows<'a>(value: &'a Value, key: &str) -> impl Iterator<Item = &'a Value> {
    object_rows(value.as_object(), key)
}
