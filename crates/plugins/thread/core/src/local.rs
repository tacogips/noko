//! Local Threads authorization, intents, and webhook utilities.
use crate::InvalidInput;
use subtle::ConstantTimeEq;

/// Build a Threads OAuth authorization URL.
fn auth_url(
    client_id: &str,
    redirect_uri: &str,
    scopes: &[&str],
    state: &str,
) -> Result<String, InvalidInput> {
    if client_id.is_empty() || redirect_uri.is_empty() || scopes.is_empty() || state.is_empty() {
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
/// Add a PKCE S256 challenge for a caller-held RFC 7636 verifier.
pub fn auth_url_pkce(
    client_id: &str,
    redirect_uri: &str,
    scopes: &[&str],
    state: &str,
    verifier: &str,
    pinned_redirect_uri: &str,
) -> Result<String, InvalidInput> {
    if redirect_uri != pinned_redirect_uri || pinned_redirect_uri.is_empty() {
        return Err(InvalidInput);
    }
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    if !(43..=128).contains(&verifier.len())
        || !verifier
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~".contains(&b))
    {
        return Err(InvalidInput);
    }
    let mut url = url::Url::parse(&auth_url(client_id, redirect_uri, scopes, state)?)
        .map_err(|_| InvalidInput)?;
    let digest = ring::digest::digest(&ring::digest::SHA256, verifier.as_bytes());
    url.query_pairs_mut()
        .append_pair("code_challenge", &URL_SAFE_NO_PAD.encode(digest.as_ref()))
        .append_pair("code_challenge_method", "S256");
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
    if mode != "subscribe"
        || expected.is_empty()
        || !bool::from(presented.as_bytes().ct_eq(expected.as_bytes()))
    {
        return Err(InvalidInput);
    }
    Ok(challenge)
}
/// Maximum size of a webhook payload in bytes.
pub const MAX_WEBHOOK_BODY: usize = 1024 * 1024;

/// Authenticate the raw body using the provider's SHA-256 signature format.
pub fn verify_webhook_signature(secret: &[u8], body: &[u8], signature: &str) -> bool {
    if secret.is_empty() || body.len() > MAX_WEBHOOK_BODY {
        return false;
    }
    let Some(hex) = signature.strip_prefix("sha256=") else {
        return false;
    };
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return false;
    }
    let mut provided = [0_u8; 32];
    for (i, pair) in hex.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let Ok(text) = std::str::from_utf8(pair) else {
            return false;
        };
        let Ok(byte) = u8::from_str_radix(text, 16) else {
            return false;
        };
        provided[i] = byte;
    }
    let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, secret);
    ring::hmac::verify(&key, body, &provided).is_ok()
}

/// Parse a JSON webhook payload without losing unknown fields.
pub fn webhook_parse(body: &[u8]) -> Result<serde_json::Value, InvalidInput> {
    if body.len() > MAX_WEBHOOK_BODY {
        return Err(InvalidInput);
    }
    serde_json::from_slice(body).map_err(|_| InvalidInput)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn webhook_signature_authenticates_raw_body_and_enforces_limit() {
        let body = br#"{"entry":[]}"#;
        let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, b"synthetic");
        let signature = format!(
            "sha256={}",
            ring::hmac::sign(&key, body)
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        assert!(verify_webhook_signature(b"synthetic", body, &signature));
        for bad in ["", "sha256=12", "sha256=zzzz", signature.as_str()] {
            assert!(!verify_webhook_signature(b"wrong", body, bad));
        }
        assert!(!verify_webhook_signature(
            b"synthetic",
            b"different",
            &signature
        ));
        assert!(!verify_webhook_signature(b"", body, &signature));
        assert!(webhook_parse(&vec![b' '; MAX_WEBHOOK_BODY + 1]).is_err());
    }
    #[test]
    fn pkce_s256_uses_rfc7636_vector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let url = auth_url_pkce(
            "id",
            "https://example.test/cb",
            &["threads_basic"],
            "state",
            verifier,
            "https://example.test/cb",
        )
        .unwrap();
        assert!(url.contains("code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"));
        assert!(url.contains("code_challenge_method=S256"));
        assert!(
            auth_url_pkce(
                "id",
                "https://example.test/cb",
                &["threads_basic"],
                "state",
                "short",
                "https://example.test/cb"
            )
            .is_err()
        );
    }
    #[test]
    fn auth_requires_state_pkce_and_pinned_redirect() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        assert!(
            auth_url_pkce(
                "id",
                "https://example.test/cb",
                &["threads_basic"],
                "",
                verifier,
                "https://example.test/cb"
            )
            .is_err()
        );
        assert!(
            auth_url_pkce(
                "id",
                "https://example.test/cb",
                &["threads_basic"],
                "state",
                "",
                "https://example.test/cb"
            )
            .is_err()
        );
        assert!(
            auth_url_pkce(
                "id",
                "https://hostile.example/cb",
                &["threads_basic"],
                "state",
                verifier,
                "https://example.test/cb"
            )
            .is_err()
        );
    }
    #[test]
    fn constructs_urls_and_validates_webhooks() {
        assert!(intent_post("a & b").unwrap().contains("text=a+%26+b"));
        assert!(
            intent_follow("someone")
                .unwrap()
                .contains("username=someone")
        );
        assert!(
            auth_url_pkce(
                "id",
                "https://example.test/cb",
                &["threads_basic"],
                "state",
                "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
                "https://example.test/cb"
            )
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
