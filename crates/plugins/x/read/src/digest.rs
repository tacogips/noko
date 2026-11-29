//! Input handling for read-only digest operations.

use noko_plugin_x_core::{
    env::{EnvMap, digest_account},
    error::{XError, XErrorCode},
};
use serde_json::{Value, json};

/// Resolve the explicitly configured account, without a personal default.
pub fn account_username(input: Option<&str>, env: &EnvMap) -> Result<String, XError> {
    let configured = digest_account(env)?;
    let account = input
        .filter(|value| !value.trim().is_empty())
        .or(configured)
        .ok_or_else(|| XError::new(XErrorCode::ValidationError, "Account username is required"))?;
    Ok(account.to_owned())
}

/// Clamp the requested number of posts to the supported range.
#[must_use]
pub fn max_posts(requested: u64) -> u64 {
    requested.clamp(5, 50)
}

/// Produce the payload for a digest that has nothing to send.
#[must_use]
pub fn no_digest_output() -> Value {
    json!({"status": "no_digest", "shouldSendTelegram": false, "when": {"always": true}})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absent_account_fails_and_explicit_account_wins() {
        let mut env = EnvMap::new();
        assert_eq!(
            account_username(None, &env).unwrap_err().code,
            XErrorCode::ValidationError
        );
        env.insert("NOKO_X_DIGEST_ACCOUNT_USERNAME".into(), "configured".into());
        assert_eq!(
            account_username(Some("explicit"), &env).unwrap(),
            "explicit"
        );
    }

    #[test]
    fn bounds_and_empty_output_match_contract() {
        assert_eq!(max_posts(0), 5);
        assert_eq!(max_posts(100), 50);
        let output = no_digest_output();
        assert_eq!(output["status"], "no_digest");
        assert_eq!(output["shouldSendTelegram"], false);
        assert_eq!(output["when"]["always"], true);
    }
}

/// Select fetched timeline posts inside an inclusive window and after a numeric cursor.
/// Returns an error for malformed window bounds so an invalid workflow cannot silently
/// include posts outside the intended window.
pub fn normalize_fetched_posts(
    input: &Value,
    start: &str,
    end: &str,
    since_id: &str,
    limit: u64,
) -> Result<Value, XError> {
    use chrono::DateTime;
    let invalid = || XError::new(XErrorCode::ValidationError, "Invalid digest window");
    let start_time = DateTime::parse_from_rfc3339(start).map_err(|_| invalid())?;
    let end_time = DateTime::parse_from_rfc3339(end).map_err(|_| invalid())?;
    if start_time > end_time {
        return Err(invalid());
    }
    let timeline = input.pointer("/xGateway/data/data/followingTimeline");
    let posts = timeline
        .and_then(|value| value.get("posts"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let cursor = since_id.parse::<u128>().ok();
    let mut max_id = cursor;
    let mut selected = Vec::new();
    for mut post in posts.iter().filter(|post| post.is_object()).cloned() {
        let id = post.get("id").and_then(Value::as_str).unwrap_or("");
        let numeric_id = id.parse::<u128>().ok();
        if let Some(id) = numeric_id {
            max_id = Some(max_id.map_or(id, |previous| previous.max(id)));
        }
        let created = post
            .get("createdAt")
            .and_then(Value::as_str)
            .and_then(|value| DateTime::parse_from_rfc3339(value).ok());
        if created.is_some_and(|date| date < start_time || date > end_time)
            || cursor
                .zip(numeric_id)
                .is_some_and(|(since, id)| id <= since)
        {
            continue;
        }
        let username = post
            .pointer("/author/username")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim_start_matches('@')
            .to_owned();
        let id = id.to_owned();
        if let Some(object) = post.as_object_mut() {
            object.insert(
                "postUrl".into(),
                json!(format!("https://x.com/{username}/status/{id}")),
            );
            object.insert(
                "authorUrl".into(),
                json!(format!("https://x.com/{username}")),
            );
        }
        selected.push((numeric_id, post));
    }
    selected.sort_by_key(|item| std::cmp::Reverse(item.0));
    selected.truncate(max_posts(limit) as usize);
    let selected: Vec<Value> = selected.into_iter().map(|(_, post)| post).collect();
    Ok(json!({
        "fetchWindow": {"startIso": start, "endIso": end},
        "sinceId": since_id,
        "maxPosts": max_posts(limit),
        "fetchedPostCount": posts.len(),
        "selectedPostCount": selected.len(),
        "maxFetchedPostId": max_id.map(|value| value.to_string()).unwrap_or_else(|| since_id.to_owned()),
        "pageInfo": timeline.and_then(|value| value.get("pageInfo")).cloned().unwrap_or_else(|| json!({})),
        "selectedPosts": selected,
        "when": {"always": true}
    }))
}

#[cfg(test)]
mod normalize_tests {
    use super::*;

    #[test]
    fn selects_window_and_cursor_and_retains_highest_fetched_id() {
        let input = json!({"xGateway":{"data":{"data":{"followingTimeline":{"posts":[
            {"id":"101","createdAt":"2026-01-01T12:00:00Z","author":{"username":"alice"}},
            {"id":"102","createdAt":"2026-01-03T12:00:00Z","author":{"username":"alice"}},
            {"id":"99","createdAt":"2026-01-01T12:00:00Z","author":{"username":"alice"}}
        ]}}}}});
        let result = normalize_fetched_posts(
            &input,
            "2026-01-01T00:00:00Z",
            "2026-01-02T00:00:00Z",
            "100",
            5,
        )
        .unwrap();
        assert_eq!(result["selectedPostCount"], 1);
        assert_eq!(result["selectedPosts"][0]["id"], "101");
        assert_eq!(
            result["selectedPosts"][0]["postUrl"],
            "https://x.com/alice/status/101"
        );
        assert_eq!(result["maxFetchedPostId"], "102");
        assert!(normalize_fetched_posts(&input, "bad", "2026-01-02T00:00:00Z", "", 5).is_err());
    }
}
