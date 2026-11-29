//! OAuth 1.0a request signing primitives.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use ring::hmac;
use zeroize::Zeroizing;

/// Percent-encode UTF-8 bytes according to RFC 5849 section 3.6.
#[must_use]
pub fn percent_encode(input: &str) -> String {
    let mut out = String::new();
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            out.push(char::from(byte));
        } else {
            use std::fmt::Write;
            let _ = write!(out, "%{byte:02X}");
        }
    }
    out
}

/// Sign a request using its normalized base URI and all decoded request parameters.
///
/// Parameters must include OAuth fields, query fields and eligible form fields,
/// excluding `oauth_signature`. Duplicate names are preserved and sorted by
/// encoded name and value as required by RFC 5849.
#[must_use]
pub fn oauth1_signature(
    method: &str,
    base_uri: &str,
    parameters: &[(&str, &str)],
    consumer_secret: &str,
    token_secret: &str,
) -> String {
    let mut encoded: Vec<(String, String)> = parameters
        .iter()
        .filter(|(name, _)| *name != "oauth_signature")
        .map(|(name, value)| (percent_encode(name), percent_encode(value)))
        .collect();
    encoded.sort_unstable();
    let normalized = encoded
        .iter()
        .map(|(name, value)| format!("{name}={value}"))
        .collect::<Vec<_>>()
        .join("&");
    let base = format!(
        "{}&{}&{}",
        method.to_ascii_uppercase(),
        percent_encode(base_uri),
        percent_encode(&normalized)
    );
    let key = Zeroizing::new(format!(
        "{}&{}",
        percent_encode(consumer_secret),
        percent_encode(token_secret)
    ));
    let signing_key = hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, key.as_bytes());
    STANDARD.encode(hmac::sign(&signing_key, base.as_bytes()).as_ref())
}

#[cfg(test)]
mod tests {
    use super::{oauth1_signature, percent_encode};

    #[test]
    fn rfc_5849_signature_example() {
        let params = [
            ("b5", "=%3D"),
            ("a3", "a"),
            ("c@", ""),
            ("a2", "r b"),
            ("oauth_consumer_key", "9djdj82h48djs9d2"),
            ("oauth_token", "kkk9d7dh3k39sjv7"),
            ("oauth_signature_method", "HMAC-SHA1"),
            ("oauth_timestamp", "137131201"),
            ("oauth_nonce", "7d8f3e4a"),
            ("c2", ""),
            ("a3", "2 q"),
        ];
        assert_eq!(
            oauth1_signature(
                "POST",
                "http://example.com/request",
                &params,
                "j49sk3j29djd",
                "dh893hdasih9"
            ),
            "r6/TJjbCOr97/+UU0NsvSne7s5g="
        );
    }

    #[test]
    fn encoding_uses_uppercase_hex_and_percent_encodes_utf8() {
        assert_eq!(percent_encode("a b/~é"), "a%20b%2F~%C3%A9");
    }
}
