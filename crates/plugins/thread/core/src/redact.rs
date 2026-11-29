//! Redact credentials before displaying provider output or errors.

/// Mask credential fields and active secrets, including URL-encoded representations.
pub fn scrub(text: &str, secrets: &[&str]) -> String {
    // Redact before truncation. Handle JSON, form, and percent-encoded separators.
    let pattern = regex::Regex::new(r#"(?i)(access_token|client_secret|input_token)(["']?\s*(?:=|:|%3[dD]|%3[aA])\s*(?:["']|%22|%27)?)[^\s&,'"}\]<>]+"#)
        .expect("fixed redaction pattern");
    let mut result = pattern.replace_all(text, "$1$2[REDACTED]").into_owned();
    for secret in secrets.iter().filter(|s| !s.is_empty()) {
        result = result.replace(secret, "[REDACTED]");
        let encoded: String = form_urlencoded::byte_serialize(secret.as_bytes()).collect();
        if encoded != *secret {
            let escaped = regex::escape(&encoded);
            if let Ok(pattern) = regex::RegexBuilder::new(&escaped)
                .case_insensitive(true)
                .build()
            {
                result = pattern.replace_all(&result, "[REDACTED]").into_owned();
            }
            let plus = encoded.replace("%20", "+");
            result = result.replace(&plus, "[REDACTED]");
        }
    }
    result
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scrubs_raw_encoded_and_named_credentials() {
        let text = r#"access_token=abc&client_secret=def {"input_token":"ghi"} opaque%2Fsecret opaque/secret"#;
        let result = scrub(text, &["opaque/secret"]);
        for value in ["abc", "def", "ghi", "opaque/secret", "opaque%2Fsecret"] {
            assert!(!result.contains(value), "{result}");
        }
    }
    #[test]
    fn all_named_secrets_are_scrubbed_raw_and_encoded() {
        let text = "access_token=access/raw&client_secret=client/raw&input_token=input/raw access%2Fraw client%2Fraw input%2Fraw";
        let result = scrub(text, &["access/raw", "client/raw", "input/raw"]);
        for value in [
            "access/raw",
            "client/raw",
            "input/raw",
            "access%2Fraw",
            "client%2Fraw",
            "input%2Fraw",
        ] {
            assert!(!result.contains(value), "{result}");
        }
    }
}
