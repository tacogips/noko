//! Guarded feed and Hacker News acquisition.

use crate::{CollectConfig, CollectError, CollectionLimits, MAX_BYTES, fetch_public};
use serde_json::{Value, json};

/// Official Hacker News endpoint for the current top-story ranking.
pub const HN_TOP_STORIES_URL: &str = "https://hacker-news.firebaseio.com/v0/topstories.json";

/// Public Algolia endpoint for historical Hacker News search rankings.
pub const HN_ALGOLIA_SEARCH_URL: &str = "https://hn.algolia.com/api/v1/search";

fn window(
    options: &Value,
) -> Result<(chrono::DateTime<chrono::Utc>, chrono::DateTime<chrono::Utc>), String> {
    let date = |key| {
        options
            .get(key)
            .and_then(Value::as_str)
            .and_then(|text| chrono::DateTime::parse_from_rfc3339(text).ok())
            .map(|date| date.with_timezone(&chrono::Utc))
            .ok_or_else(|| "invalid collection window".to_owned())
    };
    let start = date("start")?;
    let end = date("end")?;
    if start >= end {
        return Err("invalid collection window".into());
    }
    Ok((start, end))
}

fn limit(options: &Value) -> Result<usize, String> {
    options
        .get("maximumItems")
        .map_or(Some(20), Value::as_u64)
        .filter(|value| (1..=20).contains(value))
        .map(|value| value as usize)
        .ok_or_else(|| "invalid maximumItems".to_owned())
}

fn output(
    config: &CollectConfig,
    records: Vec<Value>,
    mut state: Value,
    coverage: &str,
    failures: usize,
) -> Result<Value, String> {
    let scope = scope(&config.options)?;
    let state_map = state.as_object_mut().ok_or("invalid prior state")?;
    if state_map
        .get("_webCollection")
        .and_then(Value::as_object)
        .is_some_and(|marker| marker.get("scope").and_then(Value::as_str) != Some(&scope))
    {
        for key in [
            "seen",
            "etag",
            "last_modified",
            "candidate_selection",
            "ranked_selection",
            "last_scan",
        ] {
            state_map.remove(key);
        }
    }
    let mut seen = state_map
        .get("seen")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let mut selected = Vec::new();
    let mut remaining = MAX_BYTES
        .saturating_sub(1_000_000)
        .saturating_sub(
            serde_json::to_vec(&state_map)
                .map_err(|_| "invalid state")?
                .len(),
        )
        .saturating_sub(
            serde_json::to_vec(&config.context)
                .map_err(|_| "invalid context")?
                .len(),
        );
    for record in records {
        let identity = record
            .get("identity")
            .and_then(Value::as_str)
            .ok_or("invalid record identity")?;
        let key = if coverage == "current-feed-top-candidates" {
            let hash = ring::digest::digest(&ring::digest::SHA256, identity.as_bytes());
            hash.as_ref()[..12]
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>()
        } else {
            identity.to_owned()
        };
        let fingerprint = if coverage == "current-feed-top-candidates" {
            let data = format!(
                "{}{}{}",
                record["title"].as_str().unwrap_or(""),
                record["text"].as_str().unwrap_or(""),
                record["published_at"].as_str().unwrap_or("")
            );
            let hash = ring::digest::digest(&ring::digest::SHA256, data.as_bytes());
            Some(
                hash.as_ref()[..12]
                    .iter()
                    .map(|byte| format!("{byte:02x}"))
                    .collect::<String>(),
            )
        } else {
            None
        };
        if seen.get(&key).is_some_and(|previous| {
            fingerprint.as_ref().is_none_or(|fingerprint| {
                previous.get("fingerprint").and_then(Value::as_str) == Some(fingerprint)
            })
        }) {
            continue;
        }
        let size = serde_json::to_vec(&record)
            .map_err(|_| "invalid record")?
            .len()
            + 1;
        if size > remaining {
            continue;
        }
        remaining -= size;
        seen.insert(
            key,
            json!({"seen_at":chrono::Utc::now().to_rfc3339(), "fingerprint":fingerprint}),
        );
        selected.push(record);
    }
    state_map.insert("seen".into(), Value::Object(seen));
    state_map.insert(
        "_webCollection".into(),
        json!({"scope":scope,
        "start":config.options["start"], "end":config.options["end"]}),
    );
    let records = selected;
    let result = json!({"kind":"web-collection", "has_progress":!records.is_empty(),
        "records":records, "state":state, "scan":{"coverage":coverage, "unavailable":failures},
        "acquisition_complete":false, "status":"partial_failed", "context":config.context,
        "when":{"always":true}});
    if serde_json::to_vec(&result)
        .map_err(|_| "invalid output")?
        .len()
        > MAX_BYTES
    {
        return Err("output exceeds size limit".into());
    }
    Ok(result)
}

fn scope(options: &Value) -> Result<String, String> {
    let mut value = options.as_object().cloned().ok_or("invalid options")?;
    for key in [
        "previous",
        "start",
        "end",
        "maxConcurrency",
        "selectionSignature",
    ] {
        value.remove(key);
    }
    let mut value = Value::Object(value);
    value.sort_all_objects();
    let encoded = serde_json::to_vec(&value).map_err(|_| "invalid options")?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &encoded);
    Ok(hash
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}

fn limits(config: &CollectConfig, state: &Value) -> Result<CollectionLimits, String> {
    let now = std::time::SystemTime::now();
    config
        .collection_limits(
            state,
            1_000_000,
            400_000,
            now,
            now + std::time::Duration::from_secs(122),
        )
        .map_err(|error: CollectError| error.to_string())
}

fn blocked(options: &Value) -> Vec<String> {
    options
        .get("blockedHosts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect()
}

/// Convert an RSS or Atom document to bounded records without performing network access.
pub fn feed_records(xml: &str, source: &str, options: &Value) -> Result<Vec<Value>, String> {
    let (start, end) = window(options)?;
    let maximum = limit(options)?;
    let items =
        noko_plugin_web_strategy::extract_feed(xml, source, 200).map_err(|_| "invalid feed")?;
    let mut records = Vec::new();
    for item in items {
        let Some(date) = item.published else { continue };
        if date < start || date >= end || date > chrono::Utc::now() {
            continue;
        }
        let url = url::Url::parse(&item.url).map_err(|_| "invalid feed URL")?;
        if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
            continue;
        }
        records.push(json!({"identity":item.url, "url":item.url, "title":item.title,
            "text":"", "published_at":date.to_rfc3339(), "fetched_at":chrono::Utc::now().to_rfc3339(),
            "content_scope":"feed-excerpt"}));
        if records.len() == maximum {
            break;
        }
    }
    Ok(records)
}

/// Acquire and parse a feed through the public HTTPS connector.
pub async fn collect_feed(config: &CollectConfig) -> Result<Value, String> {
    collect_feed_with(config, |source, hosts, bounds| async move {
        fetch_public(&source, &hosts, bounds)
            .await
            .map_err(|_| "feed acquisition failed".to_owned())
    })
    .await
}

async fn collect_feed_with<F, Fut>(config: &CollectConfig, fetch: F) -> Result<Value, String>
where
    F: Fn(String, Vec<String>, CollectionLimits) -> Fut,
    Fut: std::future::Future<Output = Result<http::Response<Vec<u8>>, String>>,
{
    let source = config
        .options
        .get("url")
        .and_then(Value::as_str)
        .ok_or("feed URL required")?;
    let state = config
        .options
        .get("previous")
        .cloned()
        .unwrap_or_else(|| json!({}));
    if !state.is_object() {
        return Err("invalid prior state".into());
    }
    let response = fetch(
        source.to_owned(),
        blocked(&config.options),
        limits(config, &state)?,
    )
    .await?;
    if !response.status().is_success() {
        return Err("feed request failed".into());
    }
    let xml = std::str::from_utf8(response.body()).map_err(|_| "invalid feed encoding")?;
    let mut records = feed_records(xml, source, &config.options)?;
    let failures = acquire_articles(
        &mut records,
        &config.options,
        &fetch,
        limits(config, &state)?,
    )
    .await?;
    output(
        config,
        records,
        state,
        "current-feed-top-candidates",
        failures,
    )
}

async fn acquire_articles<F, Fut>(
    records: &mut [Value],
    options: &Value,
    fetch: &F,
    bounds: CollectionLimits,
) -> Result<usize, String>
where
    F: Fn(String, Vec<String>, CollectionLimits) -> Fut,
    Fut: std::future::Future<Output = Result<http::Response<Vec<u8>>, String>>,
{
    let enabled = options
        .get("fetchArticles")
        .map_or(Some(true), Value::as_bool)
        .ok_or("invalid fetchArticles")?;
    if !enabled {
        return Ok(0);
    }
    let mut failures = 0;
    for record in records {
        let Some(url) = record.get("url").and_then(Value::as_str) else {
            failures += 1;
            continue;
        };
        if url.starts_with("https://news.ycombinator.com/item?id=") {
            continue;
        }
        let article = fetch(url.to_owned(), blocked(options), bounds).await;
        let text = article
            .ok()
            .filter(|response| response.status().is_success())
            .and_then(|response| String::from_utf8(response.into_body()).ok());
        if let Some(text) = text {
            record["text"] = json!(noko_plugin_web_strategy::strip_html(&text));
            record["content_scope"] = json!("article");
        } else {
            failures += 1;
        }
    }
    Ok(failures)
}

/// Validate one Hacker News item and convert eligible stories to a wire record.
pub fn hn_record(value: &Value, id: u64, options: &Value) -> Result<Option<Value>, String> {
    let (start, end) = window(options)?;
    if value.is_null() || value["deleted"] == true || value["dead"] == true {
        return Ok(None);
    }
    if value["id"].as_u64() != Some(id) {
        return Err("story identity mismatch".into());
    }
    if value
        .get("type")
        .and_then(Value::as_str)
        .is_some_and(|kind| kind != "story")
    {
        return Ok(None);
    }
    let score = value["score"].as_i64().ok_or("invalid story score")?;
    let minimum = options
        .get("minimumPoints")
        .map_or(Some(20), Value::as_i64)
        .filter(|value| (0..=10000).contains(value))
        .ok_or("invalid minimumPoints")?;
    let date = value["time"]
        .as_i64()
        .and_then(|t| chrono::DateTime::from_timestamp(t, 0))
        .ok_or("invalid story date")?;
    if score < minimum || date < start || date >= end || date > chrono::Utc::now() {
        return Ok(None);
    }
    let title = value["title"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or("invalid story title")?;
    let fallback = format!("https://news.ycombinator.com/item?id={id}");
    let target = value["url"]
        .as_str()
        .and_then(|raw| url::Url::parse(raw).ok())
        .filter(|url| {
            url.scheme() == "https" && url.username().is_empty() && url.password().is_none()
        })
        .map_or(fallback, |url| url.to_string());
    Ok(Some(
        json!({"identity":id.to_string(), "url":target, "title":title,
        "text":value["text"].as_str().unwrap_or(""), "published_at":date.to_rfc3339(),
        "fetched_at":chrono::Utc::now().to_rfc3339(), "content_scope":"title-and-excerpt"}),
    ))
}

/// Acquire a current or historical Hacker News ranking and its bounded story set.
pub async fn collect_hacker_news(config: &CollectConfig) -> Result<Value, String> {
    collect_hacker_news_with(config, |source, hosts, bounds| async move {
        if source
            .strip_prefix(HN_ALGOLIA_SEARCH_URL)
            .is_some_and(|query| query.starts_with('?'))
        {
            return fetch_algolia_ranking(&source, bounds).await;
        }
        fetch_public(&source, &hosts, bounds)
            .await
            .map_err(|_| "story acquisition failed".to_owned())
    })
    .await
}

async fn fetch_algolia_ranking(
    source: &str,
    bounds: CollectionLimits,
) -> Result<http::Response<Vec<u8>>, String> {
    let deadline = bounds
        .deadline
        .duration_since(std::time::SystemTime::now())
        .map_err(|_| "ranking deadline elapsed")?;
    let url = url::Url::parse(source).map_err(|_| "invalid ranking URL")?;
    let request = http::Request::new(bytes::Bytes::new());
    // This provider has a fixed HTTPS endpoint, so a redirect is a failed ranking.
    tokio::time::timeout(
        deadline,
        noko_plugin_web_core::transport::send_public(&url, request, bounds.response_bytes),
    )
    .await
    .map_err(|_| "ranking deadline elapsed")?
    .map_err(|_| "ranking request failed".to_owned())
}

async fn collect_hacker_news_with<F, Fut>(config: &CollectConfig, fetch: F) -> Result<Value, String>
where
    F: Fn(String, Vec<String>, CollectionLimits) -> Fut,
    Fut: std::future::Future<Output = Result<http::Response<Vec<u8>>, String>>,
{
    if config.options.get("url").is_some() || !blocked(&config.options).is_empty() {
        return Err("invalid Hacker News options".into());
    }
    let state = config
        .options
        .get("previous")
        .cloned()
        .unwrap_or_else(|| json!({}));
    if !state.is_object() {
        return Err("invalid prior state".into());
    }
    let limits = limits(config, &state)?;
    let historical = config.options.get("historical") == Some(&Value::Bool(true));
    let maximum = limit(&config.options)?;
    let (start, end) = window(&config.options)?;
    let ranking_url = if historical {
        if end - start > chrono::Duration::hours(25) {
            return Err("historical window exceeds 25 hours".into());
        }
        let minimum = config
            .options
            .get("minimumPoints")
            .map_or(Some(20), Value::as_i64)
            .filter(|value| (0..=10000).contains(value))
            .ok_or("invalid minimumPoints")?;
        let mut url = url::Url::parse(HN_ALGOLIA_SEARCH_URL).map_err(|_| "invalid ranking URL")?;
        url.query_pairs_mut()
            .append_pair("query", "")
            .append_pair("tags", "story")
            .append_pair(
                "numericFilters",
                &format!(
                    "created_at_i>={},created_at_i<{},points>={minimum}",
                    start.timestamp() + i64::from(start.timestamp_subsec_nanos() != 0),
                    end.timestamp() + i64::from(end.timestamp_subsec_nanos() != 0)
                ),
            )
            .append_pair("hitsPerPage", &maximum.to_string())
            .append_pair("page", "0");
        url.to_string()
    } else {
        HN_TOP_STORIES_URL.to_owned()
    };
    let response = fetch(ranking_url, Vec::new(), limits).await?;
    if !response.status().is_success() {
        return Err("ranking request failed".into());
    }
    let ranking: Value = serde_json::from_slice(response.body()).map_err(|_| "invalid ranking")?;
    let entries = if historical {
        ranking.get("hits")
    } else {
        Some(&ranking)
    }
    .and_then(Value::as_array)
    .ok_or("invalid ranking")?;
    let mut ids = Vec::new();
    let mut failures = 0;
    for entry in entries.iter().take(maximum) {
        let id = if historical {
            entry
                .get("objectID")
                .and_then(Value::as_str)
                .and_then(|id| id.parse::<u64>().ok())
                .filter(|_| entry.get("points").and_then(Value::as_i64).is_some())
        } else {
            entry.as_u64()
        };
        match id.filter(|id| *id > 0) {
            Some(id) if !ids.contains(&id) => ids.push(id),
            Some(_) => {}
            None => failures += 1,
        }
    }
    let mut records = Vec::new();
    for id in ids {
        let url = format!("https://hacker-news.firebaseio.com/v0/item/{id}.json");
        let item = fetch(url, Vec::new(), limits).await;
        let parsed = item
            .ok()
            .filter(|response| response.status().is_success())
            .and_then(|response| serde_json::from_slice::<Value>(response.body()).ok());
        match parsed.map(|value| hn_record(&value, id, &config.options)) {
            Some(Ok(Some(record))) => records.push(record),
            Some(Ok(None)) => {}
            _ => failures += 1,
        }
    }
    failures += acquire_articles(&mut records, &config.options, &fetch, limits).await?;
    output(
        config,
        records,
        state,
        if historical {
            "algolia-popularity-top-candidates"
        } else {
            "current-top-listing-only"
        },
        failures,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scope_uses_feature_off_digest() {
        let options = json!({"z":{"y":1,"a":2},"a":3});
        assert_eq!(
            scope(&options).unwrap(),
            "add01fd4fd57f50da80fc6292d72abb84a1436a3e1182ee736d3b765050a35d3"
        );
    }
    fn options() -> Value {
        json!({"start":"2024-01-01T00:00:00Z", "end":"2024-02-01T00:00:00Z"})
    }
    #[tokio::test]
    async fn historical_ranking_is_guarded_and_collects_valid_stories() {
        let opts = json!({"start":"2024-01-03T00:00:00Z", "end":"2024-01-04T00:00:00Z", "historical":true});
        let config = CollectConfig {
            options: opts,
            context: Value::Null,
            action: crate::Action::Collect,
        };
        let result = collect_hacker_news_with(&config, |url, hosts, _| async move {
            assert!(hosts.is_empty());
            if url.starts_with("https://hn.algolia.com/") {
                let parsed = url::Url::parse(&url).unwrap();
                let query: std::collections::HashMap<_, _> =
                    parsed.query_pairs().into_owned().collect();
                assert_eq!(
                    query["numericFilters"],
                    "created_at_i>=1704240000,created_at_i<1704326400,points>=20"
                );
                Ok(http::Response::new(
                    br#"{"hits":[{"objectID":"42","points":50}]}"#.to_vec(),
                ))
            } else {
                assert_eq!(url, "https://hacker-news.firebaseio.com/v0/item/42.json");
                Ok(http::Response::new(
                    br#"{"id":42,"type":"story","score":50,"time":1704240300,"title":"Story"}"#
                        .to_vec(),
                ))
            }
        })
        .await
        .unwrap();
        assert_eq!(
            result["scan"]["coverage"],
            "algolia-popularity-top-candidates"
        );
        assert_eq!(result["records"][0]["identity"], "42");
        let mut invalid = config;
        invalid.options["end"] = json!("2024-01-05T00:00:00Z");
        assert!(
            collect_hacker_news_with(&invalid, |_, _, _| async {
                panic!("must reject before request")
            })
            .await
            .is_err()
        );
    }
    #[test]
    fn feed_and_hn_are_bounded_and_reject_invalid_entries() {
        let xml = "<rss><channel><item><title>A</title><link>https://example.com/a</link><pubDate>2024-01-03T00:00:00Z</pubDate></item></channel></rss>";
        assert_eq!(
            feed_records(xml, "https://example.com/", &options())
                .unwrap()
                .len(),
            1
        );
        assert!(feed_records("<!DOCTYPE x><rss/>", "https://example.com/", &options()).is_err());
        let story = json!({"id":1,"type":"story","score":42,"time":1704240000,"title":"A"});
        assert!(hn_record(&story, 1, &options()).unwrap().is_some());
        assert!(hn_record(&story, 2, &options()).is_err());
    }

    #[test]
    fn emitted_stories_are_deduplicated_until_scope_changes() {
        let config = CollectConfig {
            options: options(),
            context: Value::Null,
            action: crate::Action::Collect,
        };
        let record = json!({"identity":"1", "title":"A"});
        let first = output(
            &config,
            vec![record.clone()],
            json!({}),
            "current-top-listing-only",
            0,
        )
        .unwrap();
        assert_eq!(first["records"].as_array().unwrap().len(), 1);
        let second = output(
            &config,
            vec![record.clone()],
            first["state"].clone(),
            "current-top-listing-only",
            0,
        )
        .unwrap();
        assert!(second["records"].as_array().unwrap().is_empty());
        let mut changed = config;
        changed.options["minimumPoints"] = json!(30);
        let third = output(
            &changed,
            vec![record],
            second["state"].clone(),
            "current-top-listing-only",
            0,
        )
        .unwrap();
        assert_eq!(third["records"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn changed_feed_entries_are_emitted_again() {
        let config = CollectConfig {
            options: options(),
            context: Value::Null,
            action: crate::Action::Collect,
        };
        let record = json!({"identity":"https://example.com/a", "title":"first"});
        let first = output(
            &config,
            vec![record.clone()],
            json!({}),
            "current-feed-top-candidates",
            0,
        )
        .unwrap();
        let unchanged = output(
            &config,
            vec![record.clone()],
            first["state"].clone(),
            "current-feed-top-candidates",
            0,
        )
        .unwrap();
        assert!(unchanged["records"].as_array().unwrap().is_empty());
        let mut changed = record;
        changed["title"] = json!("second");
        let updated = output(
            &config,
            vec![changed],
            unchanged["state"].clone(),
            "current-feed-top-candidates",
            0,
        )
        .unwrap();
        assert_eq!(updated["records"].as_array().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn injected_feed_acquisition_propagates_policy_and_rejects_http_failure() {
        let mut opts = options();
        opts["url"] = json!("https://example.com/feed");
        opts["blockedHosts"] = json!(["blocked.example"]);
        let config = CollectConfig {
            options: opts,
            context: Value::Null,
            action: crate::Action::Collect,
        };
        let xml = b"<rss><channel><item><title>A</title><link>https://example.com/a</link><pubDate>2024-01-03T00:00:00Z</pubDate></item></channel></rss>";
        let result = collect_feed_with(&config, |url, hosts, bounds| async move {
            assert_eq!(hosts, vec!["blocked.example"]);
            assert_eq!(bounds.response_bytes, 2 * 1024 * 1024);
            match url.as_str() {
                "https://example.com/feed" => Ok(http::Response::new(xml.to_vec())),
                "https://example.com/a" => Ok(http::Response::new(b"<p>Article body</p>".to_vec())),
                _ => panic!("unexpected request"),
            }
        })
        .await
        .unwrap();
        assert_eq!(result["records"].as_array().unwrap().len(), 1);
        assert_eq!(result["records"][0]["text"], "Article body");
        assert_eq!(result["records"][0]["content_scope"], "article");
        assert_eq!(result["state"]["seen"].as_object().unwrap().len(), 1);
        let failed = collect_feed_with(&config, |_, _, _| async {
            Ok(http::Response::builder()
                .status(503)
                .body(Vec::new())
                .unwrap())
        })
        .await;
        assert!(failed.is_err());
    }
}

#[cfg(test)]
mod hn_loopback;

#[cfg(test)]
mod rss_loopback;
