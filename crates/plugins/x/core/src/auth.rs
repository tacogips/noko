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

/// Encode decoded request parameters as an RFC 5849 query string.
///
/// The result has no leading `?`. Pair order and repeated names are preserved.
/// Supply the same decoded names and values to the OAuth signer. In particular,
/// a literal plus or percent in an opaque continuation token must be encoded
/// here so the provider decodes the exact value the signer saw.
#[must_use]
pub fn encode_request_query(parameters: &[(&str, &str)]) -> String {
    let mut query = String::new();
    for (name, value) in parameters {
        if !query.is_empty() {
            query.push('&');
        }
        query.push_str(&percent_encode(name));
        query.push('=');
        query.push_str(&percent_encode(value));
    }
    query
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
    use super::{encode_request_query, oauth1_signature, percent_encode};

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
    fn request_query_preserves_the_signed_continuation_and_duplicate_values() {
        let parameters = [
            ("query", "from:alice hello"),
            ("next_token", "opaque+/%2F==☃"),
            ("tag", ""),
            ("tag", "a&b"),
            ("field?", "x=y"),
        ];
        let wire = encode_request_query(&parameters);
        assert_eq!(
            wire,
            "query=from%3Aalice%20hello&next_token=opaque%2B%2F%252F%3D%3D%E2%98%83&tag=&tag=a%26b&field%3F=x%3Dy"
        );
        assert!(encode_request_query(&[]).is_empty());

        let decoded: Vec<_> = form_urlencoded::parse(wire.as_bytes()).collect();
        let received: Vec<_> = decoded
            .iter()
            .map(|(name, value)| (name.as_ref(), value.as_ref()))
            .collect();
        assert_eq!(received, parameters);

        let base = "https://example.test/2/tweets/search/recent";
        assert_eq!(
            oauth1_signature("GET", base, &received, "", ""),
            oauth1_signature("GET", base, &parameters, "", "")
        );
    }

    #[test]
    fn encoding_uses_uppercase_hex_and_percent_encodes_utf8() {
        assert_eq!(percent_encode("a b/~é"), "a%20b%2F~%C3%A9");
    }
}
