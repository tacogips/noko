//! Local Threads authorization, intents, and webhook utilities.
use crate::InvalidInput;

/// Build a Threads OAuth authorization URL.
pub fn auth_url(
    client_id: &str,
    redirect_uri: &str,
    scopes: &[&str],
    state: &str,
) -> Result<String, InvalidInput> {
    if client_id.is_empty() || redirect_uri.is_empty() || scopes.is_empty() {
        return Err(InvalidInput);
    }
    url::Url::parse(redirect_uri).map_err(|_| InvalidInput)?;
    let mut url =
        url::Url::parse("https://threads.com/oauth/authorize").map_err(|_| InvalidInput)?;
    url.query_pairs_mut()
        .append_pair("client_id", client_id)
        .append_pair("redirect_uri", redirect_uri)
        .append_pair("scope", &scopes.join(","))
        .append_pair("response_type", "code");
    if !state.is_empty() {
        url.query_pairs_mut().append_pair("state", state);
    }
    Ok(url.into())
}
/// Build an intent to compose a post.
pub fn intent_post(text: &str) -> Result<String, InvalidInput> {
    let mut url =
        url::Url::parse("https://www.threads.com/intent/post").map_err(|_| InvalidInput)?;
    url.query_pairs_mut().append_pair("text", text);
    Ok(url.into())
}
/// Build a post intent from the supported optional fields.
pub fn intent_post_options(
    options: &std::collections::BTreeMap<String, String>,
) -> Result<String, InvalidInput> {
    let mut url =
        url::Url::parse("https://www.threads.com/intent/post").map_err(|_| InvalidInput)?;
    if let Some(value) = options.get("reply-control")
        && ![
            "everyone",
            "accounts_you_follow",
            "mentioned_only",
            "parent_post_author_only",
            "followers_only",
        ]
        .contains(&value.as_str())
    {
        return Err(InvalidInput);
    }
    for (flag, name) in [
        ("text", "text"),
        ("url", "url"),
        ("tag", "tag"),
        ("reply-control", "reply_control"),
        ("reply-post-shortcode", "reply_post_shortcode"),
        ("quote-post-shortcode", "quote_post_shortcode"),
    ] {
        if let Some(value) = options.get(flag) {
            url.query_pairs_mut().append_pair(name, value);
        }
    }
    Ok(url.into())
}
/// Build an intent to follow a named account.
pub fn intent_follow(username: &str) -> Result<String, InvalidInput> {
    if username.is_empty() {
        return Err(InvalidInput);
    }
    let mut url =
        url::Url::parse("https://www.threads.com/intent/follow").map_err(|_| InvalidInput)?;
    url.query_pairs_mut().append_pair("username", username);
    Ok(url.into())
}
/// Validate a webhook subscription and return its challenge.
pub fn webhook_verify<'a>(
    mode: &str,
    presented: &str,
    expected: &str,
    challenge: &'a str,
) -> Result<&'a str, InvalidInput> {
    if mode != "subscribe" || expected.is_empty() || presented != expected {
        return Err(InvalidInput);
    }
    Ok(challenge)
}
/// Parse a JSON webhook payload without losing unknown fields.
pub fn webhook_parse(body: &[u8]) -> Result<serde_json::Value, InvalidInput> {
    serde_json::from_slice(body).map_err(|_| InvalidInput)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn constructs_urls_and_validates_webhooks() {
        assert!(intent_post("a & b").unwrap().contains("text=a+%26+b"));
        assert!(
            intent_follow("someone")
                .unwrap()
                .contains("username=someone")
        );
        assert!(
            auth_url("id", "https://example.test/cb", &["threads_basic"], "state")
                .unwrap()
                .contains("response_type=code")
        );
        assert_eq!(
            webhook_verify("subscribe", "a", "a", "challenge"),
            Ok("challenge")
        );
        assert!(webhook_verify("subscribe", "b", "a", "challenge").is_err());
        assert_eq!(
            webhook_parse(br#"{"entry":[{"id":"1"}]}"#).unwrap()["entry"][0]["id"],
            "1"
        );
    }
}
