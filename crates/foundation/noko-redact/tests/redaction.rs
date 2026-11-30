use noko_redact::{DEFAULT_MIN_SECRET_LEN, REDACTED_MARKER, Redactor, is_sensitive_key};
use proptest::prelude::*;
use serde_json::json;

#[test]
fn stream_redacts_split_overlaps_and_utf8_without_crossing_streams() {
    let mut redactor = Redactor::new();
    redactor.register_secret("abcde");
    redactor.register_secret("bcdefg");
    redactor.register_secret("秘密の値");
    let mut first = redactor.stream();
    let mut second = redactor.stream();
    let mut output = first.push("前 abc");
    assert_eq!(second.push("ordinary"), "");
    output.push_str(&first.push("defg 後 秘密"));
    output.push_str(&first.push("の値!"));
    output.push_str(&first.finish());
    assert_eq!(output, "前 [REDACTED] 後 [REDACTED]!");
    assert_eq!(second.finish(), "ordinary");
    assert_eq!(redactor.redact_str("abcdefg"), "a[REDACTED]");
}

#[test]
fn stream_masks_ambiguous_eof_and_discards_cancelled_suffix() {
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-token");
    let mut stream = redactor.stream();
    let mut result = stream.push("before secret-");
    result.push_str(&stream.finish());
    assert_eq!(result, "before [REDACTED]");
    let mut cancelled = redactor.stream();
    let emitted = cancelled.push("safe secret-");
    cancelled.cancel();
    assert!(!emitted.contains("secret-"));
}

#[test]
fn longest_match_and_debug_do_not_expose_secrets() {
    let mut redactor = Redactor::new();
    redactor.register_env_values([
        "secret".to_owned(),
        "secret-long-token".to_owned(),
        "secret".to_owned(),
    ]);
    assert_eq!(
        redactor.redact_str("prefix secret-long-token suffix secret"),
        "prefix [REDACTED] suffix [REDACTED]"
    );
    let debug = format!("{redactor:?}");
    assert!(!debug.contains("secret-long-token"));
    assert!(!debug.contains("\"secret\""));
    assert!(debug.contains("secret_count: 2"));
}

#[test]
fn longer_later_match_takes_priority() {
    let mut redactor = Redactor::new();
    redactor.register_secret("abcde");
    redactor.register_secret("bcdefg");
    assert_eq!(redactor.redact_str("abcdefg"), "a[REDACTED]");
    assert_eq!(redactor.redact_bytes(b"\xffabcdefg"), b"\xffa[REDACTED]");
}

#[test]
fn minimum_length_and_whitespace_are_respected() {
    assert_eq!(DEFAULT_MIN_SECRET_LEN, 4);
    let mut redactor = Redactor::new();
    redactor.register_env_values(["".into(), "   ".into(), "ab".into()]);
    assert_eq!(redactor.redact_str("ab   "), "ab   ");
    let mut short = Redactor::with_min_secret_len(0);
    short.register_secret("");
    short.register_secret("  ");
    short.register_secret("ab");
    assert_eq!(short.redact_str("zabz"), "z[REDACTED]z");
}

#[test]
fn sensitive_keys_normalize_case_and_separators() {
    for key in [
        "Authorization",
        "proxy-authorization",
        "cookie",
        "token",
        "secret",
        "password",
        "api_key",
        "apikey",
        "api-key",
        "privateKey",
        "clientSecret",
        "pairingCode",
    ] {
        assert!(is_sensitive_key(key), "{key}");
    }
    for key in ["public", "token_count", "notpassword", ""] {
        assert!(!is_sensitive_key(key), "{key}");
    }
}

#[test]
fn nested_json_redacts_sensitive_values_and_registered_strings() {
    let mut redactor = Redactor::new();
    redactor.register_secret("hidden-value");
    let input = json!({"authorization":"Bearer xyz", "nested":{"pairingCode":"abc", "count":3}, "public":"hello hidden-value", "items":[{"api-key":42, "password":false, "secret":null, "token":{"x":1}}, "hidden-value"]});
    let expected = json!({"authorization":"[REDACTED]", "nested":{"pairingCode":"[REDACTED]", "count":3}, "public":"hello [REDACTED]", "items":[{"api-key":"[REDACTED]", "password":"[REDACTED]", "secret":"[REDACTED]", "token":"[REDACTED]"}, "[REDACTED]"]});
    assert_eq!(redactor.redact_json(&input), expected);
}

#[test]
fn raw_bytes_and_inserted_marker_are_handled_once() {
    let mut redactor = Redactor::new();
    redactor.register_secret("token");
    redactor.register_secret("REDACTED");
    let mut expected = vec![0xff, 0xfe];
    expected.extend_from_slice(REDACTED_MARKER.as_bytes());
    expected.push(0x80);
    assert_eq!(redactor.redact_bytes(b"\xff\xfetoken\x80"), expected);
    assert_eq!(redactor.redact_str("token"), REDACTED_MARKER);
}

proptest! {
    #[test]
    fn arbitrary_secrets_are_removed_from_text(secret in "[a-z]{4,40}", prefix in "[A-Z ]{0,40}", suffix in "[A-Z ]{0,40}") {
        let mut redactor = Redactor::new();
        redactor.register_secret(secret.clone());
        let input = format!("{prefix}{secret}{suffix}{secret}");
        let result = redactor.redact_str(&input);
        prop_assert!(!result.contains(&secret));
        prop_assert_eq!(result, format!("{prefix}{REDACTED_MARKER}{suffix}{REDACTED_MARKER}"));
    }

    #[test]
    fn arbitrary_secrets_are_removed_from_invalid_bytes(secret in "[a-z]{4,40}", prefix in proptest::collection::vec(0x80u8..=0xff, 0..40), suffix in proptest::collection::vec(0x80u8..=0xff, 0..40)) {
        let mut redactor = Redactor::new();
        redactor.register_secret(secret.clone());
        let mut input = prefix.clone();
        input.extend_from_slice(secret.as_bytes());
        input.extend_from_slice(&suffix);
        let result = redactor.redact_bytes(&input);
        prop_assert!(!result.windows(secret.len()).any(|window| window == secret.as_bytes()));
        let mut expected = prefix;
        expected.extend_from_slice(REDACTED_MARKER.as_bytes());
        expected.extend_from_slice(&suffix);
        prop_assert_eq!(result, expected);
    }
}
