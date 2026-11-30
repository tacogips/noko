//! Pure digest operations over resolved workflow inputs.

use noko_plugin_x_core::{
    env::EnvMap,
    error::{XError, XErrorCode},
};
use serde_json::{Map, Value, json};

mod normalize;
pub mod state;
mod summary;

pub use normalize::{normalize_fetched_posts, normalize_from_upstream};
pub use summary::validate_summary_output;

/// Resolve an explicit account or the highest-priority nonempty configured account.
pub fn account_username(input: Option<&str>, env: &EnvMap) -> Result<String, XError> {
    if let Some(account) = input.filter(|value| !value.trim().is_empty()) {
        return Ok(account.to_owned());
    }
    [
        "NOKO_X_DIGEST_ACCOUNT_USERNAME",
        "RIELA_X_DIGEST_ACCOUNT_USERNAME",
        "X_GW_ACCOUNT_USERNAME",
    ]
    .into_iter()
    .filter_map(|key| env.get(key).map(|value| value.trim()))
    .find(|value| !value.is_empty())
    .map(str::to_owned)
    .ok_or_else(|| invalid("Account username is required"))
}

/// Clamp the requested number of posts to the supported range.
#[must_use]
pub fn max_posts(requested: u64) -> u64 {
    requested.clamp(5, 50)
}

/// Yield object payloads in upstream workflow order.
pub fn upstream_payloads(input: &Value) -> impl Iterator<Item = &Map<String, Value>> {
    input
        .get("upstream")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|value| value.pointer("/output/payload")?.as_object())
}

/// Produce the fallback digest payload and preserve the last upstream persistence result.
#[must_use]
pub fn no_digest_from_upstream(input: &Value) -> Value {
    let payload = upstream_payloads(input).last();
    let persisted = payload
        .is_some_and(|payload| payload.get("persisted").and_then(Value::as_bool) == Some(true));
    json!({
        "status": "no_digest",
        "shouldSendTelegram": false,
        "replyText": "",
        "maxFetchedPostId": payload.and_then(|row| nonempty(row.get("maxFetchedPostId"))).unwrap_or(""),
        "stateFile": payload.and_then(|row| nonempty(row.get("stateFile"))).unwrap_or(""),
        "persisted": persisted,
        "when": {"always": true}
    })
}

/// Produce the fallback payload when there is no upstream persistence result.
#[must_use]
pub fn no_digest_output() -> Value {
    no_digest_from_upstream(&Value::Null)
}

const MAX_OUTPUT_BYTES: usize = 8_000_000;

fn bounded_output(value: Value) -> Result<Value, XError> {
    if serde_json::to_vec(&value).is_ok_and(|bytes| bytes.len() <= MAX_OUTPUT_BYTES) {
        Ok(value)
    } else {
        Err(invalid("Digest output exceeds its byte limit"))
    }
}

fn invalid(message: &'static str) -> XError {
    XError::new(XErrorCode::ValidationError, message)
}

fn nonempty(value: Option<&Value>) -> Option<&str> {
    value
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
}

fn author_username(post: &Value) -> &str {
    let text = nonempty(post.pointer("/author/username")).unwrap_or("");
    text.strip_prefix('@').unwrap_or(text)
}

fn post_url(post: &Value) -> String {
    if let Some(url) = nonempty(post.get("postUrl")) {
        return url.to_owned();
    }
    let username = author_username(post);
    match nonempty(post.get("id")) {
        Some(id) if !username.is_empty() => format!("https://x.com/{username}/status/{id}"),
        _ => String::new(),
    }
}

fn author_url(post: &Value) -> String {
    if let Some(url) = nonempty(post.get("authorUrl")) {
        return url.to_owned();
    }
    let username = author_username(post);
    if username.is_empty() {
        String::new()
    } else {
        format!("https://x.com/{username}")
    }
}

#[cfg(test)]
mod tests;
