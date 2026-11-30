//! Normalize the following-timeline gateway payload and select the digest window.

use std::cmp::Reverse;

use chrono::DateTime;
use noko_clock::InstantUtc;
use noko_plugin_x_core::error::XError;
use serde_json::{Map, Value, json};

use super::{
    author_url, bounded_output, invalid, max_posts, nonempty, post_url, upstream_payloads,
};

const TIMELINE_PATH: &str = "/xGateway/data/data/followingTimeline";
const COUNT_FIELDS: &[&str] = &[
    "impressionCount",
    "likeCount",
    "replyCount",
    "repostCount",
    "quoteCount",
    "bookmarkCount",
];

/// Use the first cursor and gateway payloads supplied by the ordered workflow input.
pub fn normalize_from_upstream(input: &Value, now: InstantUtc) -> Result<Value, XError> {
    let cursor = upstream_payloads(input).find(|payload| {
        nonempty(payload.get("windowStartIso")).is_some()
            && nonempty(payload.get("requestedAt")).is_some()
            && payload.get("maxPosts").is_some_and(Value::is_number)
    });
    let data = upstream_payloads(input)
        .find_map(|payload| payload.get("xGateway").and_then(Value::as_object));
    let timeline = data
        .and_then(|gateway| gateway.get("data"))
        .and_then(|data| data.pointer("/data/followingTimeline"));
    let text = |key| {
        cursor
            .and_then(|cursor| nonempty(cursor.get(key)))
            .unwrap_or("")
    };
    let field = |key| cursor.and_then(|cursor| cursor.get(key));
    let start = text("windowStartIso");
    let end = text("requestedAt");
    // read-state normally emits integers in 5..=50. Bound a hand-supplied
    // limit before it can grow the retained set or underflow a slice.
    let limit = field("maxPosts").and_then(Value::as_f64).unwrap_or(50.0);
    if !(0.0..=u64::MAX as f64).contains(&limit) {
        return Err(invalid("Invalid digest post limit"));
    }
    normalize_timeline(
        timeline,
        &FetchWindow {
            start,
            end,
            start_time: date(start),
            end_time: date(end).unwrap_or(now),
            since_id: text("sinceId"),
            limit: max_posts(limit as u64),
            lookback: Some(
                field("lookbackMinutes")
                    .cloned()
                    .unwrap_or_else(|| json!(60)),
            ),
        },
        false,
    )
}

/// Select a direct gateway payload using an explicit inclusive range and cursor.
pub fn normalize_fetched_posts(
    input: &Value,
    start: &str,
    end: &str,
    since_id: &str,
    limit: u64,
) -> Result<Value, XError> {
    let invalid_window = || invalid("Invalid digest window");
    let start_time = date(start).ok_or_else(invalid_window)?;
    let end_time = date(end).ok_or_else(invalid_window)?;
    if start_time > end_time {
        return Err(invalid_window());
    }
    normalize_timeline(
        input.pointer(TIMELINE_PATH),
        &FetchWindow {
            start,
            end,
            start_time: Some(start_time),
            end_time,
            since_id,
            limit: max_posts(limit),
            lookback: None,
        },
        true,
    )
}

struct FetchWindow<'a> {
    start: &'a str,
    end: &'a str,
    start_time: Option<InstantUtc>,
    end_time: InstantUtc,
    since_id: &'a str,
    limit: u64,
    lookback: Option<Value>,
}

fn normalize_timeline(
    timeline: Option<&Value>,
    window: &FetchWindow<'_>,
    direct_input: bool,
) -> Result<Value, XError> {
    let timeline = timeline.and_then(Value::as_object);
    let posts = timeline
        .and_then(|value| value.get("posts"))
        .and_then(Value::as_array);
    // The direct API previously accepted u128; the workflow adapter's
    // ordering and cursor contract use Swift's signed 64-bit X IDs.
    let parse_id = |id| numeric_id(id).filter(|number| direct_input || *number <= i64::MAX as u128);
    let since = parse_id(window.since_id);
    let mut highest = if direct_input {
        since.map(|id| (id, window.since_id))
    } else {
        None
    };
    let mut fetched_count = 0;
    let mut selected = Vec::new();
    for post in posts.into_iter().flatten().filter(|post| post.is_object()) {
        fetched_count += 1;
        let id = nonempty(post.get("id")).unwrap_or("");
        let numeric = parse_id(id);
        if let Some(number) = numeric
            && highest.is_none_or(|(previous, _)| previous < number)
        {
            highest = Some((number, id));
        }
        if nonempty(post.get("createdAt"))
            .and_then(date)
            .is_some_and(|created| {
                window.start_time.is_some_and(|first| created < first) || created > window.end_time
            })
            || since.zip(numeric).is_some_and(|(since, id)| id <= since)
        {
            continue;
        }
        selected.push((numeric, post));
    }
    selected.sort_by_key(|(number, _)| Reverse(*number));
    selected.truncate(window.limit as usize);
    let selected: Vec<_> = selected
        .into_iter()
        .map(|(_, post)| normalize_post(post))
        .collect();
    let mut bounds = json!({"startIso": window.start, "endIso": window.end});
    if let Some(lookback) = &window.lookback {
        bounds["lookbackMinutes"] = lookback.clone();
    }
    let highest_id = match highest {
        Some((number, _)) if direct_input => number.to_string(),
        Some((_, id)) => id.to_owned(),
        None => window.since_id.to_owned(),
    };
    bounded_output(json!({
        "status": "ok",
        "fetchWindow": bounds,
        "sinceId": window.since_id,
        "maxPosts": window.limit,
        "fetchedPostCount": fetched_count,
        "selectedPostCount": selected.len(),
        "maxFetchedPostId": highest_id,
        "pageInfo": timeline.and_then(|value| value.get("pageInfo")).cloned().unwrap_or_else(|| json!({})),
        "selectedPosts": selected,
        "when": {"always": true}
    }))
}

fn normalize_post(post: &Value) -> Value {
    let author = post.get("author");
    let metrics = post.get("metrics");
    let counts: Map<_, _> = COUNT_FIELDS
        .iter()
        .map(|name| {
            let count = metrics
                .and_then(|metrics| metrics.get(*name))
                .filter(|value| value.is_number())
                .cloned()
                .unwrap_or(Value::Null);
            ((*name).to_owned(), count)
        })
        .collect();
    let mut normalized = json!({
        "id": text(post, "id"),
        "text": text(post, "text"),
        "promotionStatus": text(post, "promotionStatus"),
        "createdAt": text(post, "createdAt"),
        "author": normalize_author(author),
        "metrics": counts,
        "media": objects(post, "media").map(normalize_media).collect::<Vec<_>>(),
        "referencedPosts": objects(post, "referencedPosts").map(normalize_reference).collect::<Vec<_>>(),
    });
    for relation in ["replyTo", "quote", "repost"] {
        if let Some(reference) = post.get(relation).filter(|reference| reference.is_object()) {
            normalized[relation] = normalize_reference(reference);
        }
    }
    normalized["postUrl"] = json!(post_url(&normalized));
    normalized["authorUrl"] = json!(author_url(&normalized));
    normalized
}

fn normalize_author(author: Option<&Value>) -> Value {
    json!({
        "username": author.map_or("", |author| text(author, "username")),
        "name": author.map_or("", |author| text(author, "name"))
    })
}

fn normalize_media(asset: &Value) -> Value {
    json!({
        "kind": text(asset, "kind"),
        "contentType": text(asset, "contentType"),
        "sourceUrl": text(asset, "sourceUrl"),
        "previewImageUrl": text(asset, "previewImageUrl"),
        "localFilePath": text(asset, "localFilePath")
    })
}

fn normalize_reference(reference: &Value) -> Value {
    json!({
        "relation": text(reference, "relation"),
        "id": text(reference, "id"),
        "text": text(reference, "text"),
        "promotionStatus": text(reference, "promotionStatus"),
        "createdAt": text(reference, "createdAt"),
        "author": normalize_author(reference.get("author"))
    })
}

fn objects<'a>(object: &'a Value, key: &str) -> impl Iterator<Item = &'a Value> {
    object
        .get(key)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|value| value.is_object())
}

fn text<'a>(post: &'a Value, key: &str) -> &'a str {
    post.get(key).and_then(Value::as_str).unwrap_or("")
}

fn numeric_id(text: &str) -> Option<u128> {
    if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
}

fn date(text: &str) -> Option<InstantUtc> {
    if text.len() > 64 {
        return None;
    }
    let value = DateTime::parse_from_rfc3339(text).ok()?;
    InstantUtc::from_timestamp_millis(value.timestamp_millis())
}
