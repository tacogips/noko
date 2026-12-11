#![forbid(unsafe_code)]

use serde_json::{Value, json};
use thiserror::Error;

pub mod feed_hn;

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

#[cfg(test)]
mod index_network_tests;

#[cfg(test)]
tokio::task_local! {
    static LOOPBACK_INDEX: std::net::SocketAddr;
}

/// Maximum encoded workflow configuration and output size.
pub const MAX_BYTES: usize = 8_000_000;

/// Invalid collector input or output.
#[derive(Debug, Error)]
pub enum CollectError {
    #[error("invalid collector input: {0}")]
    InvalidInput(&'static str),
    #[error("collector output exceeds the size limit")]
    OutputTooLarge,
}

/// Validated workflow configuration.
#[derive(Debug)]
pub struct CollectConfig {
    pub options: Value,
    pub context: Value,
    pub action: Action,
}

/// Resource limits that must be enforced by acquisition.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CollectionLimits {
    pub output_budget: usize,
    pub response_bytes: usize,
    pub deadline: std::time::SystemTime,
}

/// Collector operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Collect,
    CompactState,
}

impl CollectConfig {
    /// Validate an encoded configuration without performing any network access.
    pub fn parse(bytes: &[u8], version: Option<&str>) -> Result<Self, CollectError> {
        if bytes.len() > MAX_BYTES {
            return Err(CollectError::InvalidInput(
                "configuration exceeds the size limit",
            ));
        }
        if version.is_some_and(|version| version != "1") {
            return Err(CollectError::InvalidInput("unsupported version"));
        }
        let value: Value = serde_json::from_slice(bytes)
            .map_err(|_| CollectError::InvalidInput("configuration must be valid JSON"))?;
        let object = value.as_object().ok_or(CollectError::InvalidInput(
            "configuration must be an object",
        ))?;
        if object
            .keys()
            .any(|key| !matches!(key.as_str(), "options" | "context" | "action"))
        {
            return Err(CollectError::InvalidInput("unknown configuration key"));
        }
        let options = object
            .get("options")
            .filter(|value| value.is_object())
            .ok_or(CollectError::InvalidInput("options must be an object"))?
            .clone();
        let action = match object.get("action") {
            None => Action::Collect,
            Some(Value::String(action)) if action == "collect" => Action::Collect,
            Some(Value::String(action)) if action == "compact-state" => Action::CompactState,
            _ => return Err(CollectError::InvalidInput("unknown action")),
        };
        if action == Action::CompactState
            && options.get("kind").and_then(Value::as_str) != Some("index")
        {
            return Err(CollectError::InvalidInput(
                "compact-state requires index kind",
            ));
        }
        Ok(Self {
            options,
            context: object.get("context").cloned().unwrap_or(Value::Null),
            action,
        })
    }

    /// Validate resource limits before any acquisition begins.
    pub fn collection_limits(
        &self,
        initial_state: &Value,
        metadata_reserve: usize,
        minimum_record_budget: usize,
        now: std::time::SystemTime,
        step_deadline: std::time::SystemTime,
    ) -> Result<CollectionLimits, CollectError> {
        if self.action != Action::Collect {
            return Err(CollectError::InvalidInput("action must be collect"));
        }
        if let Some(hosts) = self.options.get("blockedHosts") {
            let hosts = hosts
                .as_array()
                .ok_or(CollectError::InvalidInput("blocked_hosts must be an array"))?;
            if hosts.len() > 20 || hosts.iter().any(|host| !host.is_string()) {
                return Err(CollectError::InvalidInput("invalid blocked_hosts"));
            }
        }
        let response_bytes = match self.options.get("max_response_bytes") {
            None => 2 * 1024 * 1024,
            Some(value) => value
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .filter(|n| *n > 0 && *n <= 8 * 1024 * 1024)
                .ok_or(CollectError::InvalidInput("invalid response limit"))?,
        };
        let context_bytes = serde_json::to_vec(&self.context)
            .map_err(|_| CollectError::OutputTooLarge)?
            .len();
        let budget = MAX_BYTES
            .checked_sub(context_bytes)
            .and_then(|n| n.checked_sub(64))
            .ok_or(CollectError::OutputTooLarge)?;
        let state_bytes = serde_json::to_vec(initial_state)
            .map_err(|_| CollectError::OutputTooLarge)?
            .len();
        let needed = state_bytes
            .checked_add(metadata_reserve)
            .and_then(|n| n.checked_add(minimum_record_budget))
            .ok_or(CollectError::OutputTooLarge)?;
        if needed > budget {
            return Err(CollectError::OutputTooLarge);
        }
        let deadline = step_deadline
            .checked_sub(std::time::Duration::from_secs(2))
            .ok_or(CollectError::InvalidInput("invalid deadline"))?
            .min(
                now.checked_add(std::time::Duration::from_secs(120))
                    .ok_or(CollectError::InvalidInput("invalid clock"))?,
            );
        if deadline <= now {
            return Err(CollectError::InvalidInput("deadline elapsed"));
        }
        Ok(CollectionLimits {
            output_budget: budget,
            response_bytes,
            deadline,
        })
    }

    /// Return the collector's provided initial state without making a network request.
    pub fn compact_state(&self, initial_state: Value) -> Result<Value, CollectError> {
        if self.action != Action::CompactState {
            return Err(CollectError::InvalidInput("action must be compact-state"));
        }
        let output = json!({"kind":"web-collection-state", "state":initial_state,
            "context":self.context, "when":{"always":true}});
        if serde_json::to_vec(&output)
            .map_err(|_| CollectError::OutputTooLarge)?
            .len()
            > MAX_BYTES
        {
            return Err(CollectError::OutputTooLarge);
        }
        Ok(output)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn index_scope_uses_feature_off_digest() {
        let options = json!({"url":"https://example.com/", "index":{"linkPattern":{"z":1,"a":2}}});
        assert_eq!(
            index_scope(&options).unwrap(),
            "f594d7802a7b03039fb375f18e72c093eba7350cb8fc93e06725e454fb6028c1"
        );
    }

    #[test]
    fn compact_state_requires_index_and_preserves_state_and_context() {
        assert!(
            CollectConfig::parse(
                br#"{"options":{"kind":"feed"},"action":"compact-state"}"#,
                None
            )
            .is_err()
        );
        let config = CollectConfig::parse(br#"{"options":{"kind":"index"},"action":"compact-state","context":{"n":9007199254740993}}"#, Some("1")).unwrap();
        let output = config.compact_state(json!({"cursor": 1})).unwrap();
        assert_eq!(output["kind"], "web-collection-state");
        assert_eq!(output["state"]["cursor"], 1);
        assert_eq!(output["context"]["n"].as_u64(), Some(9_007_199_254_740_993));
        assert_eq!(output["when"]["always"], true);
    }

    #[test]
    fn collection_limits_bound_budget_hosts_response_and_deadline() {
        use std::time::{Duration, UNIX_EPOCH};
        let now = UNIX_EPOCH + Duration::from_secs(1000);
        let config = CollectConfig::parse(br#"{"options":{}}"#, None).unwrap();
        let limits = config
            .collection_limits(&json!({}), 100, 200, now, now + Duration::from_secs(300))
            .unwrap();
        assert_eq!(limits.response_bytes, 2 * 1024 * 1024);
        assert_eq!(limits.deadline, now + Duration::from_secs(120));
        assert!(
            config
                .collection_limits(
                    &json!({}),
                    MAX_BYTES,
                    200,
                    now,
                    now + Duration::from_secs(300)
                )
                .is_err()
        );
        assert!(
            config
                .collection_limits(&json!({}), 0, 0, now, now + Duration::from_secs(2))
                .is_err()
        );
        let hosts = vec!["example.com"; 21];
        let config = CollectConfig::parse(
            json!({"options":{"blockedHosts":hosts}})
                .to_string()
                .as_bytes(),
            None,
        )
        .unwrap();
        assert!(
            config
                .collection_limits(&json!({}), 0, 0, now, now + Duration::from_secs(30))
                .is_err()
        );
    }

    #[test]
    fn rejects_invalid_contract_inputs() {
        assert!(CollectConfig::parse(br#"{"options":{},"unknown":1}"#, None).is_err());
        assert!(CollectConfig::parse(br#"{"options":[]}"#, None).is_err());
        assert!(CollectConfig::parse(br#"{"options":{},"action":"other"}"#, None).is_err());
        assert!(CollectConfig::parse(br#"{"options":{}}"#, Some("2")).is_err());
        assert!(CollectConfig::parse(&vec![b' '; MAX_BYTES + 1], None).is_err());
    }

    #[test]
    fn index_scope_invalidation_and_bounded_seen_are_deterministic() {
        let mut options = json!({"kind":"index", "url":"https://example.com/", "start":"2024-01-01T00:00:00Z", "end":"2024-02-01T00:00:00Z", "index":{"linkPattern":"^/.*$", "maximumSeenEntries":20}});
        let scope = index_scope(&options).unwrap();
        let mut seen = serde_json::Map::new();
        for n in 0..21 {
            seen.insert(
                format!("{n:02}"),
                json!({"seen_at":format!("2024-01-{:02}T00:00:00Z", n + 1)}),
            );
        }
        options["previous"] = json!({"seen":seen, "_webCollection":{"scope":scope}, "custom":7});
        let state = initial_index_state(&options).unwrap();
        assert_eq!(state["seen"].as_object().unwrap().len(), 20);
        assert!(state["seen"].get("00").is_none());
        assert_eq!(state["custom"], 7);
        options["url"] = json!("https://other.example/");
        let state = initial_index_state(&options).unwrap();
        assert!(state.get("seen").is_none());
        assert_eq!(state["custom"], 7);
    }
}

/// Fetch a public HTTPS resource with per-hop validation and a strict deadline.
pub async fn fetch_public(
    input: &str,
    blocked_hosts: &[String],
    limits: CollectionLimits,
) -> Result<http::Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    fetch_public_inner(input, blocked_hosts, limits, false, false).await
}

fn index_scope(options: &Value) -> Result<String, CollectError> {
    let index = &options["index"];
    let page = options
        .get("pageOptions")
        .cloned()
        .unwrap_or_else(|| json!({}));
    let mut scope = json!({
        "kind": "index", "url": options["url"],
        "timezone": options.get("timezone").unwrap_or(&json!("UTC")),
        "maximum": options.get("maximumItems").unwrap_or(&json!(20)),
        "minimumPoints": options.get("minimumPoints").unwrap_or(&json!(20)),
        "fetchArticles": options.get("fetchArticles").unwrap_or(&json!(true)),
        "historical": options.get("historical").unwrap_or(&json!(false)),
        "policy": options.get("selectionPolicy").unwrap_or(&json!("publisher-order-v1")),
        "selectionPrefix": options.get("selectionKeyPrefix").unwrap_or(&json!("")),
        "entities": {}, "blockedHosts": options.get("blockedHosts").unwrap_or(&json!([])),
        "page": {"mode": page.get("mode").unwrap_or(&json!("auto")),
            "minimum": page.get("minTextChars").unwrap_or(&json!(400)),
            "waitMs": page.get("waitMs").unwrap_or(&json!(1500)),
            "timeoutMs": page.get("timeoutMs").unwrap_or(&json!(20000)),
            "maximum": page.get("maxTextChars").unwrap_or(&json!(20000))},
        "index": {"linkPattern": index["linkPattern"],
            "metadataOnly": index.get("metadataOnly").unwrap_or(&json!(false)),
            "publicationJSONLDType": index.get("publicationJSONLDType").unwrap_or(&Value::Null)}
    });
    scope.sort_all_objects();
    let encoded =
        serde_json::to_vec(&scope).map_err(|_| CollectError::InvalidInput("invalid scope"))?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &encoded);
    Ok(hash
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect())
}

fn bounded_seen(value: &mut serde_json::Map<String, Value>, maximum: usize) {
    let Some(seen) = value.get_mut("seen").and_then(Value::as_object_mut) else {
        return;
    };
    if seen.len() <= maximum {
        return;
    }
    let mut entries: Vec<_> = seen
        .iter()
        .map(|(key, value)| {
            let date = value
                .get("last_seen_at")
                .or_else(|| value.get("seen_at"))
                .and_then(Value::as_str)
                .and_then(|date| chrono::DateTime::parse_from_rfc3339(date).ok());
            (key.clone(), date)
        })
        .collect();
    entries.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let keep: std::collections::HashSet<_> =
        entries.into_iter().take(maximum).map(|v| v.0).collect();
    seen.retain(|key, _| keep.contains(key));
}

async fn fetch_public_inner(
    input: &str,
    blocked_hosts: &[String],
    limits: CollectionLimits,
    same_origin: bool,
    same_resource: bool,
) -> Result<http::Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    use std::io;
    let invalid = |message| io::Error::new(io::ErrorKind::InvalidInput, message);
    if blocked_hosts.len() > 20 {
        return Err(invalid("too many blocked hosts").into());
    }
    let mut url = url::Url::parse(input)?;
    let initial_origin = url.origin();
    let initial_url = url.clone();
    for hop in 0..=3 {
        if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
            return Err(
                invalid("public collection requires HTTPS without user information").into(),
            );
        }
        let host = url.host_str().ok_or_else(|| invalid("missing host"))?;
        if blocked_hosts
            .iter()
            .any(|blocked| blocked.eq_ignore_ascii_case(host))
        {
            return Err(invalid("blocked host").into());
        }
        let remaining = limits
            .deadline
            .duration_since(std::time::SystemTime::now())
            .map_err(|_| invalid("deadline elapsed"))?;
        let request = http::Request::builder()
            .method(http::Method::GET)
            .body(bytes::Bytes::new())?;
        let response = tokio::time::timeout(
            remaining,
            send_index_request(&url, request, limits.response_bytes),
        )
        .await??;
        if !response.status().is_redirection() {
            return Ok(response);
        }
        if hop == 3 {
            return Err(invalid("redirect limit exceeded").into());
        }
        let location = response
            .headers()
            .get(http::header::LOCATION)
            .ok_or_else(|| invalid("redirect missing location"))?
            .to_str()?;
        url = url.join(location)?;
        if (same_origin && url.origin() != initial_origin) || (same_resource && url != initial_url)
        {
            return Err(invalid("index redirect changed destination").into());
        }
    }
    Err(invalid("redirect limit exceeded").into())
}

async fn send_index_request(
    url: &url::Url,
    request: http::Request<bytes::Bytes>,
    limit: usize,
) -> Result<http::Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    #[cfg(test)]
    if let Ok(address) = LOOPBACK_INDEX.try_with(|address| *address) {
        if url.host_str() != Some("fixture.invalid") || !address.ip().is_loopback() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid fixture destination",
            )
            .into());
        }
        let mut local = url.clone();
        local
            .set_scheme("http")
            .map_err(|_| "invalid fixture scheme")?;
        local.set_host(Some(&address.ip().to_string()))?;
        local
            .set_port(Some(address.port()))
            .map_err(|_| "invalid fixture port")?;
        return noko_plugin_web_core::transport::send_standalone(
            &local,
            request,
            limit,
            noko_plugin_web_core::ssrf::ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
        )
        .await;
    }
    noko_plugin_web_core::transport::send_public(url, request, limit).await
}

#[cfg(test)]
mod fetch_tests {
    use super::*;
    #[tokio::test]
    async fn rejects_insecure_and_blocked_urls_before_connecting() {
        let limits = CollectionLimits {
            output_budget: 1000,
            response_bytes: 1024,
            deadline: std::time::SystemTime::now() + std::time::Duration::from_secs(5),
        };
        assert!(
            fetch_public("http://example.com/", &[], limits)
                .await
                .is_err()
        );
        assert!(
            fetch_public("https://EXAMPLE.com/", &["example.com".into()], limits)
                .await
                .is_err()
        );
        assert!(
            fetch_public("https://user@example.com/", &[], limits)
                .await
                .is_err()
        );
    }
}

/// Normalize prior index state for the current scope and bounded retention policy.
pub fn initial_index_state(options: &Value) -> Result<Value, CollectError> {
    initialize_index(options).map(|(state, _)| state)
}

fn initialize_index(options: &Value) -> Result<(Value, regex::Regex), CollectError> {
    let object = options
        .as_object()
        .ok_or(CollectError::InvalidInput("options must be an object"))?;
    if object.get("kind").and_then(Value::as_str) != Some("index") {
        return Err(CollectError::InvalidInput("index kind required"));
    }
    let url = object
        .get("url")
        .and_then(Value::as_str)
        .ok_or(CollectError::InvalidInput("index URL required"))?;
    let url = url::Url::parse(url).map_err(|_| CollectError::InvalidInput("invalid index URL"))?;
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return Err(CollectError::InvalidInput("invalid index URL"));
    }
    let parse_date = |key| {
        object
            .get(key)
            .and_then(Value::as_str)
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .ok_or(CollectError::InvalidInput("invalid index date"))
    };
    if parse_date("start")? >= parse_date("end")? {
        return Err(CollectError::InvalidInput("invalid index date range"));
    }
    let index = object
        .get("index")
        .and_then(Value::as_object)
        .ok_or(CollectError::InvalidInput("index policy required"))?;
    let pattern = index
        .get("linkPattern")
        .and_then(Value::as_str)
        .ok_or(CollectError::InvalidInput("link pattern required"))?;
    if pattern.len() > 512 || !pattern.starts_with('^') || !pattern.ends_with('$') {
        return Err(CollectError::InvalidInput("invalid link pattern"));
    }
    let pattern = regex::Regex::new(pattern)
        .map_err(|_| CollectError::InvalidInput("invalid link pattern"))?;
    let mut previous = object.get("previous").cloned().unwrap_or_else(|| json!({}));
    let previous_map = previous
        .as_object_mut()
        .ok_or(CollectError::InvalidInput("invalid prior state"))?;
    let scope = index_scope(options)?;
    if previous_map
        .get("_webCollection")
        .and_then(Value::as_object)
        .is_some_and(|marker| marker.get("scope").and_then(Value::as_str) != Some(scope.as_str()))
    {
        for key in [
            "seen",
            "etag",
            "last_modified",
            "candidate_selection",
            "ranked_selection",
            "after_window",
            "article_attempts",
            "last_scan",
        ] {
            previous_map.remove(key);
        }
    }
    let maximum_seen = index
        .get("maximumSeenEntries")
        .map_or(Some(1000_u64), Value::as_u64)
        .filter(|n| (20..=10_000).contains(n))
        .ok_or(CollectError::InvalidInput("invalid maximumSeenEntries"))?;
    bounded_seen(previous_map, maximum_seen as usize);

    Ok((previous, pattern))
}

/// Inspect an index listing without acknowledging candidates that have not been acquired.
/// Unsupported metadata and incomplete acquisition remain partial results.
pub async fn inspect_index(config: &CollectConfig) -> Result<Value, String> {
    if config.action != Action::Collect {
        return Err("collect action required".into());
    }
    let (mut state, pattern) = initialize_index(&config.options).map_err(|e| e.to_string())?;
    let index = &config.options["index"];
    if index.get("publicationJSONLDType").is_some()
        || index
            .get("metadataOnly")
            .is_some_and(|value| value != &Value::Bool(false))
    {
        return Err("unsupported index metadata policy".into());
    }
    let now = std::time::SystemTime::now();
    let limits = config
        .collection_limits(
            &state,
            1_000_000,
            400_000,
            now,
            now + std::time::Duration::from_secs(122),
        )
        .map_err(|e| e.to_string())?;
    let input = config.options["url"]
        .as_str()
        .ok_or_else(|| "missing index URL".to_owned())?;
    let blocked: Vec<String> = config
        .options
        .get("blockedHosts")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    let response = fetch_public_inner(input, &blocked, limits, true, false)
        .await
        .map_err(|_| "index acquisition failed".to_owned())?;
    if !response.status().is_success() {
        return Err("index request failed".into());
    }
    let listing =
        std::str::from_utf8(response.body()).map_err(|_| "invalid index document".to_owned())?;
    let base = url::Url::parse(input).map_err(|_| "invalid index URL".to_owned())?;
    static LINKS: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r#"(?i)\bhref\s*=\s*["']([^"']+)["']"#));
    let links = LINKS.as_ref().map_err(|_| "invalid parser".to_owned())?;
    let mut seen = std::collections::HashSet::new();
    let mut candidates = Vec::new();
    for capture in links.captures_iter(listing) {
        let Some(raw) = capture.get(1) else { continue };
        let Ok(mut link) = base.join(raw.as_str()) else {
            continue;
        };
        if link.origin() != base.origin()
            || !link.username().is_empty()
            || link.password().is_some()
            || !pattern.is_match(link.path())
        {
            continue;
        }
        link.set_query(None);
        link.set_fragment(None);
        let link = link.to_string();
        if seen.insert(link.clone()) {
            candidates.push(link);
        }
    }
    let max_items = config
        .options
        .get("maximumItems")
        .map_or(Some(20), Value::as_u64)
        .filter(|n| (1..=20).contains(n))
        .ok_or_else(|| "invalid maximumItems".to_owned())? as usize;
    let max_articles = config.options["index"]
        .get("maximumArticles")
        .map_or(Some(20), Value::as_u64)
        .filter(|n| (1..=20).contains(n))
        .ok_or_else(|| "invalid maximumArticles".to_owned())? as usize;
    let start = config.options["start"]
        .as_str()
        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        .ok_or_else(|| "invalid start".to_owned())?;
    let end = config.options["end"]
        .as_str()
        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        .ok_or_else(|| "invalid end".to_owned())?;
    static TITLE: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"(?is)<title\b[^>]*>(.*?)</title\s*>"));
    static DATE: std::sync::LazyLock<Result<regex::Regex, regex::Error>> = std::sync::LazyLock::new(
        || {
            regex::Regex::new(
                r#"(?is)<meta\b[^>]*(?:property|name)\s*=\s*["'](?:article:published_time|datepublished)["'][^>]*content\s*=\s*["']([^"']+)["'][^>]*>"#,
            )
        },
    );
    let title_pattern = TITLE.as_ref().map_err(|_| "invalid parser".to_owned())?;
    let date_pattern = DATE.as_ref().map_err(|_| "invalid parser".to_owned())?;
    let mut records = Vec::new();
    let mut unavailable = 0;
    let count = candidates.len();
    let mut persisted = state
        .get("seen")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let mut remaining = limits
        .output_budget
        .saturating_sub(1_000_000)
        .saturating_sub(
            serde_json::to_vec(&state)
                .map_err(|_| "invalid state")?
                .len(),
        );
    let mut attempted = 0;
    for link in candidates.into_iter().take(max_items) {
        let digest = ring::digest::digest(&ring::digest::SHA256, link.as_bytes());
        let key: String = digest.as_ref()[..12]
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        if persisted.contains_key(&key) {
            continue;
        }
        if attempted >= max_articles {
            break;
        }
        attempted += 1;
        let page = fetch_public_inner(&link, &blocked, limits, true, true).await;
        let Ok(page) = page else {
            unavailable += 1;
            continue;
        };
        if !page.status().is_success() {
            unavailable += 1;
            continue;
        }
        let Ok(html) = std::str::from_utf8(page.body()) else {
            unavailable += 1;
            continue;
        };
        let title = title_pattern
            .captures(html)
            .and_then(|c| c.get(1))
            .map(|m| noko_plugin_web_strategy::strip_html(m.as_str()));
        let published = date_pattern
            .captures(html)
            .and_then(|c| c.get(1))
            .and_then(|m| chrono::DateTime::parse_from_rfc3339(m.as_str()).ok());
        let (Some(title), Some(published)) = (title, published) else {
            unavailable += 1;
            continue;
        };
        if published >= start && published < end && published <= chrono::Utc::now() {
            let record = json!({"identity":link, "url":link, "title":title,
                "text":"", "published_at":published.to_rfc3339(),
                "fetched_at":chrono::Utc::now().to_rfc3339(), "content_scope":"title-and-excerpt"});
            let size = serde_json::to_vec(&record)
                .map_err(|_| "invalid record")?
                .len()
                + 1;
            if size > remaining {
                unavailable += 1;
                continue;
            }
            remaining -= size;
            records.push(record);
            persisted.insert(
                key,
                json!({"seen_at":chrono::Utc::now().to_rfc3339(),
                "published_at":published.to_rfc3339(), "outcome":"inspected-candidate"}),
            );
        }
    }
    let state_object = state.as_object_mut().ok_or("invalid state")?;
    state_object.insert("seen".into(), Value::Object(persisted));
    let maximum_seen = index
        .get("maximumSeenEntries")
        .and_then(Value::as_u64)
        .unwrap_or(1000) as usize;
    bounded_seen(state_object, maximum_seen);
    state_object.insert(
        "_webCollection".into(),
        json!({"scope":index_scope(&config.options).map_err(|e| e.to_string())?,
        "start":config.options["start"], "end":config.options["end"]}),
    );
    let progress = !records.is_empty();
    let output = json!({"kind":"web-collection", "records":records, "state":state,
        "scan":{"coverage":"current-index-only", "listing_discovered":count,
            "attempted":attempted, "unavailable":unavailable},
        "acquisition_complete":false, "has_progress":progress, "status":"partial_failed",
        "context":config.context, "when":{"always":true}});
    if serde_json::to_vec(&output)
        .map_err(|_| "invalid output".to_owned())?
        .len()
        > MAX_BYTES
    {
        return Err("output exceeds size limit".into());
    }
    Ok(output)
}
