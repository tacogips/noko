//! Redact credentials before displaying provider output or errors.

pub use noko_redact::RedactionFailure;

/// Mask credential fields and active secrets, including URL-encoded representations.
pub fn scrub(text: &str, secrets: &[&str]) -> Result<String, noko_redact::RedactionFailure> {
    static PATTERN: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r#"(?i)(access_token|client_secret|input_token)(["']?\s*(?:=|:|%3[dD]|%3[aA])\s*(?:["']|%22|%27)?)(?:\[REDACTED\]|[^\s&,'"}\]<>]+)"#)
        .expect("fixed redaction pattern")
    });
    let named = PATTERN.replace_all(text, "$1$2[REDACTED]");
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_exact_secret(*secret);
    }
    redactor.scrub_response(&named)
}
/// Scrub serialized JSON with configured credentials without hiding newly issued tokens.
pub fn scrub_json(text: &str, secrets: &[&str]) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_exact_secret(*secret);
    }
    redactor.scrub_json_response(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    proptest::proptest! {
        #[test]
        fn generated_overlap_adjacency_repetition_and_scalar_secrets(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlap = secret[1..].to_owned();
            let input = format!("prefix:{secret}{secret}{overlap}:suffix");
            let output = scrub(&input, &[&secret, &overlap]).expect("safe response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlap));
            for scalar in ["null", "0", "1"] {
                let result = scrub(&format!("prefix:{scalar}{scalar}:suffix"), &[scalar]).expect("safe scalar response");
                proptest::prop_assert!(!result.contains(scalar));
            }
        }
        #[test]
        fn repeated_secrets_are_removed(secret in "[a-z]{3,12}", separator in "[-_]{0,3}") {
            let input = format!("prefix:{secret}{separator}{secret}:suffix");
            let output = scrub(&input, &[&secret]).expect("safe replacement");
            proptest::prop_assert!(!output.contains(&secret));
        }
    }
    #[test]
    fn scalar_and_marker_secrets_fail_closed_or_are_removed() {
        for secret in ["null", "0", "1"] {
            let result = scrub(&format!("before:{secret}{secret}:after"), &[secret]).unwrap();
            assert!(!result.contains(secret));
        }
    }
    #[test]
    fn scrubs_raw_encoded_and_named_credentials() {
        let text = r#"access_token=abc&client_secret=def {"input_token":"ghi"} opaque%2Fsecret opaque/secret"#;
        let result = scrub(text, &["opaque/secret"]).unwrap();
        for value in ["abc", "def", "ghi", "opaque/secret", "opaque%2Fsecret"] {
            assert!(!result.contains(value), "{result}");
        }
    }
    #[test]
    fn repeated_redaction_does_not_double_marker() {
        let first = scrub(r#"{"access_token":"abc"}"#, &[]).unwrap();
        assert_eq!(scrub(&first, &[]).unwrap(), first);
        assert!(!first.contains("[REDACTED]]"));
    }
    #[test]
    fn overlapping_and_marker_secrets_reach_fixpoint() {
        for (text, secrets) in [
            ("abc", vec!["a[REDACTED]c", "b"]),
            ("secret", vec!["REDACTED", "secret"]),
        ] {
            let first = scrub(text, &secrets);
            assert!(first.is_err());
        }
    }
    #[test]
    fn all_named_secrets_are_scrubbed_raw_and_encoded() {
        let text = "access_token=access/raw&client_secret=client/raw&input_token=input/raw access%2Fraw client%2Fraw input%2Fraw";
        let result = scrub(text, &["access/raw", "client/raw", "input/raw"]).unwrap();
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
