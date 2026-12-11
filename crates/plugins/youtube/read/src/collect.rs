use std::collections::{BTreeMap, HashSet};

use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{COLLECT_PAYLOAD_LIMIT, ReadError, Resource, get_resource_at};
use noko_plugin_youtube_core::YouTubeTransport;

/// Workflow identifiers accepted by the YouTube collection action.
pub const WORKFLOW_IDS: [&str; 2] = ["noko/youtube-collect", "riela/youtube-collect"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    options: Options,
    #[serde(default)]
    context: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Options {
    #[serde(default)]
    videos: Vec<String>,
    #[serde(default)]
    channels: Vec<String>,
    published_after: Option<DateTime<Utc>>,
    #[serde(default = "default_per_channel")]
    max_per_channel: usize,
    #[serde(default)]
    exclude_live: bool,
    max_duration_seconds: Option<u64>,
    liked_after: Option<DateTime<Utc>>,
    #[serde(default = "default_max_liked")]
    max_liked: usize,
    #[serde(default = "default_max_requests")]
    max_requests: usize,
}
fn default_max_requests() -> usize {
    100
}

fn default_per_channel() -> usize {
    10
}
fn default_max_liked() -> usize {
    50
}

/// Execute a bounded, read-only YouTube collection input as JSON.
pub async fn collect(
    transport: &YouTubeTransport,
    token: &str,
    payload: &[u8],
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ReadError> {
    collect_at(transport, super::API_ORIGIN, token, payload, cancel).await
}

async fn collect_at(
    transport: &YouTubeTransport,
    origin: &str,
    token: &str,
    payload: &[u8],
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ReadError> {
    if payload.len() > COLLECT_PAYLOAD_LIMIT {
        return Err(ReadError::InvalidRequest);
    }
    let input: Input = serde_json::from_slice(payload).map_err(|_| ReadError::InvalidRequest)?;
    let opt = input.options;
    if opt.videos.len() > 500 || opt.channels.len() > 500 {
        return Err(ReadError::LimitExceeded);
    }
    if !(1..=1000).contains(&opt.max_requests)
        || !(1..=50).contains(&opt.max_per_channel)
        || !(1..=500).contains(&opt.max_liked)
        || opt
            .max_duration_seconds
            .is_some_and(|v| !(1..=604_800).contains(&v))
        || (opt.videos.is_empty() && opt.channels.is_empty() && opt.liked_after.is_none())
        || opt
            .videos
            .iter()
            .chain(&opt.channels)
            .any(|v| v.trim().is_empty())
    {
        return Err(ReadError::InvalidRequest);
    }
    let mut ids = Vec::new();
    let mut sources = BTreeMap::<String, Vec<String>>::new();
    let mut failures = Vec::new();
    for reference in &opt.videos {
        if let Some(id) = video_id(reference.trim()) {
            add(&mut ids, &mut sources, &id, "video");
        } else {
            failures.push(json!({"target":reference,"stage":"reference","message":"Unparseable video reference"}));
        }
    }
    let mut requests = 0usize;
    let mut successful_requests = 0usize;
    let mut liked_at = BTreeMap::new();
    if let Some(after) = opt.liked_after {
        let mut cursor: Option<String> = None;
        let mut seen = HashSet::new();
        'pages: loop {
            let mut query = vec![
                ("part", "snippet,contentDetails".to_string()),
                ("playlistId", "LL".to_string()),
                ("maxResults", "50".to_string()),
            ];
            if let Some(ref c) = cursor {
                query.push(("pageToken", c.clone()));
            }
            check_request_limit(&mut requests, opt.max_requests)?;
            let page = match request(
                transport,
                origin,
                token,
                Resource::PlaylistItems,
                &query,
                cancel,
            )
            .await
            {
                Ok(page) => {
                    successful_requests += 1;
                    page
                }
                Err(error) => {
                    if fatal(&error, cancel) {
                        return Err(error);
                    }
                    failures.push(json!({"target":"LL","stage":"liked","message":"YouTube liked videos lookup failed"}));
                    break;
                }
            };
            for item in items(&page)? {
                let Some(time) = item.pointer("/snippet/publishedAt").and_then(Value::as_str)
                else {
                    continue;
                };
                let Ok(date) = DateTime::parse_from_rfc3339(time) else {
                    continue;
                };
                if date < after {
                    break 'pages;
                }
                if let Some(id) = item
                    .pointer("/contentDetails/videoId")
                    .or_else(|| item.pointer("/snippet/resourceId/videoId"))
                    .and_then(Value::as_str)
                {
                    liked_at
                        .entry(id.to_owned())
                        .or_insert_with(|| time.to_owned());
                    add(&mut ids, &mut sources, id, "liked");
                    if liked_at.len() >= opt.max_liked {
                        break 'pages;
                    }
                }
            }
            cursor = page
                .get("nextPageToken")
                .and_then(Value::as_str)
                .map(str::to_owned);
            match &cursor {
                Some(c) if seen.len() < 500 && seen.insert(c.clone()) => {}
                Some(_) => return Err(ReadError::InvalidRequest),
                None => break,
            }
        }
    }
    let priority_ids: HashSet<String> = ids.iter().cloned().collect();
    let mut resolved_channels = HashSet::new();
    for channel in &opt.channels {
        let channel = channel.trim();
        let Some(channel_reference) = channel_id_or_handle(channel) else {
            failures.push(json!({"target":channel,"stage":"reference","message":"Unparseable channel reference"}));
            continue;
        };
        let channel = channel_reference.as_str();
        let key = if channel.starts_with('@') {
            "forHandle"
        } else {
            "id"
        };
        check_request_limit(&mut requests, opt.max_requests)?;
        let page = match request(
            transport,
            origin,
            token,
            Resource::Channels,
            &[
                ("part", "snippet,contentDetails".to_string()),
                (key, channel.to_owned()),
            ],
            cancel,
        )
        .await
        {
            Ok(page) => {
                successful_requests += 1;
                page
            }
            Err(error) => {
                if fatal(&error, cancel) {
                    return Err(error);
                }
                failures.push(json!({"target":channel,"stage":"channel","message":"YouTube channel lookup failed"}));
                continue;
            }
        };
        let Some((channel_id, playlist)) = items(&page)?.first().and_then(|entry| {
            Some((
                entry.get("id")?.as_str()?,
                entry
                    .pointer("/contentDetails/relatedPlaylists/uploads")?
                    .as_str()?,
            ))
        }) else {
            failures.push(json!({"target":channel,"stage":"channel","message":"Channel uploads playlist was unavailable"}));
            continue;
        };
        if !resolved_channels.insert(channel_id.to_owned()) {
            continue;
        }
        check_request_limit(&mut requests, opt.max_requests)?;
        let page = match request(
            transport,
            origin,
            token,
            Resource::PlaylistItems,
            &[
                ("part", "snippet,contentDetails".to_string()),
                ("playlistId", playlist.to_owned()),
                ("maxResults", opt.max_per_channel.to_string()),
            ],
            cancel,
        )
        .await
        {
            Ok(page) => {
                successful_requests += 1;
                page
            }
            Err(error) => {
                if fatal(&error, cancel) {
                    return Err(error);
                }
                failures.push(json!({"target":channel,"stage":"uploads","message":"YouTube uploads lookup failed"}));
                continue;
            }
        };
        for item in items(&page)?.iter().take(opt.max_per_channel) {
            if let Some(after) = opt.published_after {
                let date = item
                    .pointer("/contentDetails/videoPublishedAt")
                    .or_else(|| item.pointer("/snippet/publishedAt"))
                    .and_then(Value::as_str)
                    .and_then(|v| DateTime::parse_from_rfc3339(v).ok());
                if date.is_none_or(|v| v < after) {
                    continue;
                }
            }
            if let Some(id) = item
                .pointer("/contentDetails/videoId")
                .or_else(|| item.pointer("/snippet/resourceId/videoId"))
                .and_then(Value::as_str)
            {
                add(&mut ids, &mut sources, id, &format!("channel:{channel_id}"));
            }
        }
    }
    let mut videos = Vec::new();
    let mut excluded_live = Vec::new();
    let mut excluded_duration = Vec::new();
    for chunk in ids.chunks(50) {
        check_request_limit(&mut requests, opt.max_requests)?;
        let page = match request(
            transport,
            origin,
            token,
            Resource::Videos,
            &[
                (
                    "part",
                    "snippet,contentDetails,liveStreamingDetails".to_string(),
                ),
                ("id", chunk.join(",")),
            ],
            cancel,
        )
        .await
        {
            Ok(page) => {
                successful_requests += 1;
                page
            }
            Err(error) => {
                if fatal(&error, cancel) {
                    return Err(error);
                }
                failures.push(json!({"target":chunk.join(","),"stage":"videos","message":"YouTube video lookup failed"}));
                continue;
            }
        };
        let entries = items(&page)?;
        for id in chunk {
            let Some(video) = entries
                .iter()
                .find(|v| v.get("id").and_then(Value::as_str) == Some(id))
            else {
                failures.push(json!({"target":id,"stage":"videos","message":"Video was not returned; it may be private or deleted"}));
                continue;
            };
            let snippet = &video["snippet"];
            let duration = video
                .pointer("/contentDetails/duration")
                .and_then(Value::as_str)
                .and_then(duration_seconds);
            if opt.exclude_live
                && matches!(
                    snippet.get("liveBroadcastContent").and_then(Value::as_str),
                    Some("live" | "upcoming")
                )
            {
                excluded_live.push(id.clone());
                continue;
            }
            if opt
                .max_duration_seconds
                .zip(duration)
                .is_some_and(|(max, v)| v > max)
            {
                excluded_duration.push(id.clone());
                continue;
            }
            let thumbs = &snippet["thumbnails"];
            let thumbnail = ["maxres", "standard", "high", "medium", "default"]
                .iter()
                .find_map(|k| thumbs.get(k)?.get("url"));
            let mut record = json!({"id":id,"url":format!("https://www.youtube.com/watch?v={id}"),"title":snippet["title"],"description":snippet["description"],"channelId":snippet["channelId"],"channelTitle":snippet["channelTitle"],"publishedAt":snippet["publishedAt"],"durationSeconds":duration,"thumbnailUrl":thumbnail,"liveBroadcastContent":snippet["liveBroadcastContent"],"defaultAudioLanguage":snippet["defaultAudioLanguage"],"tags":snippet.get("tags").cloned().unwrap_or_else(|| json!([])),"sources":sources[id]});
            if let Some(liked) = liked_at.get(id) {
                record["likedAt"] = json!(liked);
            }
            videos.push(record);
        }
    }
    // Explicit videos and liked videos keep their input order. Channel-only
    // records are sorted newest first, with stable ordering for equal dates.
    let split = videos
        .iter()
        .position(|v| !priority_ids.contains(v["id"].as_str().unwrap_or("")))
        .unwrap_or(videos.len());
    videos[split..].sort_by(|a, b| {
        b["publishedAt"]
            .as_str()
            .unwrap_or("")
            .cmp(a["publishedAt"].as_str().unwrap_or(""))
    });
    if requests > 0 && successful_requests == 0 {
        return Err(ReadError::InvalidRequest);
    }
    let mut result = json!({"videos": videos, "failures": failures, "requests": requests, "context": input.context});
    if opt.exclude_live || opt.max_duration_seconds.is_some() {
        result["excluded"] = json!({"count": excluded_live.len()+excluded_duration.len(), "live":excluded_live,"duration":excluded_duration});
    }
    result.sort_all_objects();
    let output = serde_json::to_vec(&result).map_err(|_| ReadError::InvalidRequest)?;
    if output.len() > COLLECT_PAYLOAD_LIMIT {
        return Err(ReadError::InvalidRequest);
    }
    Ok(output)
}

pub(crate) fn check_request_limit(requests: &mut usize, max: usize) -> Result<(), ReadError> {
    if *requests >= max {
        return Err(ReadError::LimitExceeded);
    }
    *requests += 1;
    Ok(())
}

fn fatal(error: &ReadError, cancel: &CancellationToken) -> bool {
    cancel.is_cancelled()
        || matches!(error, ReadError::Provider(status) if matches!(status.as_u16(), 401 | 403 | 429))
}

fn video_id(input: &str) -> Option<String> {
    if !input.contains('/')
        && input
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        return Some(input.to_owned());
    }
    let url = url::Url::parse(input).ok()?;
    let host = url.host_str()?;
    if host == "youtu.be" {
        return url
            .path_segments()?
            .next()
            .filter(|v| !v.is_empty())
            .map(str::to_owned);
    }
    if !matches!(host, "youtube.com" | "www.youtube.com" | "m.youtube.com") {
        return None;
    }
    if url.path() == "/watch" {
        return url
            .query_pairs()
            .find(|(k, _)| k == "v")
            .map(|(_, v)| v.into_owned())
            .filter(|v| !v.is_empty());
    }
    let mut segments = url.path_segments()?;
    if matches!(segments.next(), Some("shorts" | "embed" | "live")) {
        return segments.next().filter(|v| !v.is_empty()).map(str::to_owned);
    }
    None
}
fn channel_id_or_handle(input: &str) -> Option<String> {
    if !input.contains('/') && !input.is_empty() {
        return Some(input.to_owned());
    }
    let url = url::Url::parse(input).ok()?;
    if !matches!(
        url.host_str()?,
        "youtube.com" | "www.youtube.com" | "m.youtube.com"
    ) {
        return None;
    }
    let mut segments = url.path_segments()?;
    match segments.next()? {
        "channel" => segments.next().filter(|v| !v.is_empty()).map(str::to_owned),
        handle if handle.starts_with('@') => Some(handle.to_owned()),
        _ => None,
    }
}

fn add(ids: &mut Vec<String>, sources: &mut BTreeMap<String, Vec<String>>, id: &str, source: &str) {
    let entry = sources.entry(id.to_owned()).or_insert_with(|| {
        ids.push(id.to_owned());
        Vec::new()
    });
    if !entry.iter().any(|s| s == source) {
        entry.push(source.to_owned());
    }
}
fn items(page: &Value) -> Result<&Vec<Value>, ReadError> {
    page.get("items")
        .and_then(Value::as_array)
        .ok_or(ReadError::InvalidRequest)
}
async fn request(
    transport: &YouTubeTransport,
    origin: &str,
    token: &str,
    resource: Resource,
    query: &[(&str, String)],
    cancel: &CancellationToken,
) -> Result<Value, ReadError> {
    let pairs: Vec<_> = query.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let (status, body) =
        get_resource_at(transport, origin, resource, token, &pairs, cancel).await?;
    if !status.is_success() {
        return Err(ReadError::Provider(status));
    }
    if body.len() > COLLECT_PAYLOAD_LIMIT {
        return Err(ReadError::InvalidRequest);
    }
    serde_json::from_slice(&body).map_err(|_| ReadError::InvalidRequest)
}
fn duration_seconds(value: &str) -> Option<u64> {
    let mut total = 0u64;
    let mut number = 0u64;
    let mut in_time = false;
    let mut found = false;
    for c in value.strip_prefix('P')?.chars() {
        if c == 'T' {
            in_time = true;
            continue;
        }
        if let Some(d) = c.to_digit(10) {
            number = number.checked_mul(10)?.checked_add(u64::from(d))?;
            continue;
        }
        let factor = match (in_time, c) {
            (false, 'D') => 86400,
            (true, 'H') => 3600,
            (true, 'M') => 60,
            (true, 'S') => 1,
            _ => return None,
        };
        total = total.checked_add(number.checked_mul(factor)?)?;
        number = 0;
        found = true;
    }
    if found && number == 0 {
        Some(total)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path, query_param, query_param_is_missing},
    };

    #[tokio::test]
    async fn reference_and_request_limits_abort_before_extra_dispatch() {
        let server = MockServer::start().await;
        let payload = serde_json::to_vec(&json!({"options":{"videos":vec!["x"; 501]}})).unwrap();
        assert!(matches!(
            collect_at(
                &YouTubeTransport::default(),
                &server.uri(),
                "synthetic",
                &payload,
                &CancellationToken::new()
            )
            .await,
            Err(ReadError::LimitExceeded)
        ));
        let payload = serde_json::to_vec(&json!({"options":{"channels":vec!["x"; 501]}})).unwrap();
        assert!(matches!(
            collect_at(
                &YouTubeTransport::default(),
                &server.uri(),
                "synthetic",
                &payload,
                &CancellationToken::new()
            )
            .await,
            Err(ReadError::LimitExceeded)
        ));
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                json!({"items":[{"id":"x","contentDetails":{"relatedPlaylists":{"uploads":"p"}}}]}),
            ))
            .expect(1)
            .mount(&server)
            .await;
        assert!(matches!(
            collect_at(
                &YouTubeTransport::default(),
                &server.uri(),
                "synthetic",
                br#"{"options":{"channels":["x"],"maxRequests":1}}"#,
                &CancellationToken::new()
            )
            .await,
            Err(ReadError::LimitExceeded)
        ));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }

    #[tokio::test]
    async fn collects_liked_pages_and_batches_video_lookup() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/youtube/v3/playlistItems")).and(query_param_is_missing("pageToken"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"items":[{"snippet":{"publishedAt":"2025-01-02T00:00:00Z"},"contentDetails":{"videoId":"firstvideo1"}}],"nextPageToken":"cursor"}))).expect(1).mount(&server).await;
        Mock::given(method("GET")).and(path("/youtube/v3/playlistItems")).and(query_param("pageToken", "cursor"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"items":[{"snippet":{"publishedAt":"2025-01-01T00:00:00Z"},"contentDetails":{"videoId":"secondvid02"}}]}))).expect(1).mount(&server).await;
        Mock::given(method("GET")).and(path("/youtube/v3/videos")).and(query_param("id", "firstvideo1,secondvid02"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"items":[{"id":"firstvideo1","snippet":{"title":"one"}},{"id":"secondvid02","snippet":{"title":"two"}}]}))).expect(1).mount(&server).await;
        let body = collect_at(
            &YouTubeTransport::default(),
            &server.uri(),
            "synthetic",
            br#"{"options":{"likedAfter":"2024-01-01T00:00:00Z"}}"#,
            &CancellationToken::new(),
        )
        .await
        .unwrap();
        let result: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(result["videos"].as_array().unwrap().len(), 2);
        assert_eq!(result["requests"], 3);
        assert_eq!(result["videos"][0]["likedAt"], "2025-01-02T00:00:00Z");
    }

    #[tokio::test]
    async fn url_references_and_partial_failures_are_reported() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .respond_with(ResponseTemplate::new(503))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/videos"))
            .and(query_param("id", "abcvideo001,missing0001"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                json!({"items":[{"id":"abcvideo001","snippet":{"title":"example"}}]}),
            ))
            .expect(1)
            .mount(&server)
            .await;
        let body = collect_at(
            &YouTubeTransport::default(),
            &server.uri(),
            "synthetic",
            br#"{"options":{"videos":["https://youtu.be/abcvideo001","missing0001"],"channels":["UCtest"]},"context":{"z":1,"a":{"y":2,"b":3}}}"#,
            &CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(
            std::str::from_utf8(&body).unwrap(),
            r#"{"context":{"a":{"b":3,"y":2},"z":1},"failures":[{"message":"YouTube channel lookup failed","stage":"channel","target":"UCtest"},{"message":"Video was not returned; it may be private or deleted","stage":"videos","target":"missing0001"}],"requests":2,"videos":[{"channelId":null,"channelTitle":null,"defaultAudioLanguage":null,"description":null,"durationSeconds":null,"id":"abcvideo001","liveBroadcastContent":null,"publishedAt":null,"sources":["video"],"tags":[],"thumbnailUrl":null,"title":"example","url":"https://www.youtube.com/watch?v=abcvideo001"}]}"#
        );
        let result: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(result["videos"][0]["id"], "abcvideo001");
        assert_eq!(result["failures"].as_array().unwrap().len(), 2);
        assert_eq!(result["requests"], 2);
    }

    #[tokio::test]
    async fn authentication_and_quota_failures_abort_collection() {
        for status in [401, 403, 429] {
            let server = MockServer::start().await;
            Mock::given(method("GET"))
                .and(path("/youtube/v3/channels"))
                .respond_with(ResponseTemplate::new(status))
                .expect(1)
                .mount(&server)
                .await;
            assert!(
                matches!(collect_at(&YouTubeTransport::default(), &server.uri(), "synthetic", br#"{"options":{"videos":["x"],"channels":["UCtest"]}}"#, &CancellationToken::new()).await, Err(ReadError::Provider(s)) if s.as_u16() == status)
            );
        }
    }

    #[tokio::test]
    async fn rejects_output_exceeding_payload_limit() {
        let server = MockServer::start().await;
        let huge = "a".repeat(COLLECT_PAYLOAD_LIMIT);
        Mock::given(method("GET"))
            .and(path("/youtube/v3/videos"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(
                    json!({"items":[{"id":"videoid0001","snippet":{"title":huge}}]}),
                ),
            )
            .expect(1)
            .mount(&server)
            .await;
        assert!(
            collect_at(
                &YouTubeTransport::default(),
                &server.uri(),
                "synthetic",
                br#"{"options":{"videos":["videoid0001"]}}"#,
                &CancellationToken::new()
            )
            .await
            .is_err()
        );
    }

    #[tokio::test]
    async fn rejects_oversize_and_invalid_caps_before_request() {
        let server = MockServer::start().await;
        for payload in [
            vec![b' '; COLLECT_PAYLOAD_LIMIT + 1],
            br#"{"options":{"videos":["x"],"maxPerChannel":51}}"#.to_vec(),
            br#"{"options":{"videos":["x"],"maxLiked":501}}"#.to_vec(),
        ] {
            assert!(
                collect_at(
                    &YouTubeTransport::default(),
                    &server.uri(),
                    "synthetic",
                    &payload,
                    &CancellationToken::new()
                )
                .await
                .is_err()
            );
        }
        assert!(server.received_requests().await.unwrap().is_empty());
    }
}
