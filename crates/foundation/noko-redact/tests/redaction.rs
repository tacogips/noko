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
fn sensitive_keys_cover_token_cookie_and_credential_variants() {
    for key in [
        "access_token",
        "access-token",
        "accessToken",
        "AccessToken",
        "ACCESS_TOKEN",
        "refresh_token",
        "refreshToken",
        "Refresh-Token",
        "id_token",
        "idToken",
        "ID-TOKEN",
        "x-api-key",
        "X-API-Key",
        "x_api_key",
        "xApiKey",
        "set-cookie",
        "Set-Cookie",
        "set_cookie",
        "setCookie",
        "jwt",
        "JWT",
        "credentials",
        "Credentials",
        "secret_key",
        "secret-key",
        "secretKey",
        "SECRET_KEY",
        "passphrase",
        "passPhrase",
        "pass_phrase",
        "assertion",
        "Assertion",
    ] {
        assert!(is_sensitive_key(key), "{key}");
    }
}

#[test]
fn usage_counters_and_token_metadata_are_preserved() {
    for key in [
        "token_type",
        "tokenType",
        "token_count",
        "tokenCount",
        "tokens",
        "max_tokens",
        "maxTokens",
        "max_output_tokens",
        "max_total_tokens",
        "input_tokens",
        "output_tokens",
        "total_tokens",
        "prompt_tokens",
        "completion_tokens",
        "cache_read_input_tokens",
        "access_token_expires_in",
        "next_page_token",
        "nextPageToken",
        "assertions",
        "credential_count",
    ] {
        assert!(!is_sensitive_key(key), "{key}");
    }
    let usage = json!({"token_type":"Bearer", "max_tokens":512, "usage":{"input_tokens":3, "token_count":9}});
    assert_eq!(Redactor::new().redact_json(&usage), usage);
}

fn stream_all(redactor: &Redactor, chunks: &[&str]) -> String {
    let mut stream = redactor.stream();
    let mut output: String = chunks.iter().map(|chunk| stream.push(chunk)).collect();
    output.push_str(&stream.finish());
    output
}

#[test]
fn clean_eof_preserves_a_single_trailing_prefix_byte() {
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-token");
    assert_eq!(stream_all(&redactor, &["status: pass"]), "status: pass");
    assert_eq!(stream_all(&redactor, &["s"]), "s");
    assert_eq!(stream_all(&redactor, &["logs", ""]), "logs");
    assert_eq!(stream_all(&redactor, &["ok se"]), "ok [REDACTED]");
    assert_eq!(stream_all(&redactor, &["ok s", "e"]), "ok [REDACTED]");
    assert_eq!(stream_all(&redactor, &["secret-tokens"]), "[REDACTED]s");
}

#[test]
fn clean_eof_keeps_the_longest_partial_across_overlapping_secrets() {
    // The final byte is a one-byte prefix of both secrets, and also ends a
    // three-byte prefix of the first.
    let mut repeating = Redactor::new();
    repeating.register_secret("abab-tail");
    repeating.register_secret("a-other");
    assert_eq!(stream_all(&repeating, &["x ab", "a"]), "x [REDACTED]");

    let mut several = Redactor::new();
    several.register_secret("zzzz");
    several.register_secret("qrstuv");
    several.register_secret("vwxyz");
    // "qrstu" is a long partial of one secret although "z" starts another.
    assert_eq!(stream_all(&several, &["1 qrs", "tu"]), "1 [REDACTED]");
    // A complete match keeps its last byte masked even though it also starts
    // another secret.
    assert_eq!(stream_all(&several, &["2 qrstuv"]), "2 [REDACTED]");
    assert_eq!(stream_all(&several, &["3 v"]), "3 v");
    assert_eq!(stream_all(&several, &["4 vw"]), "4 [REDACTED]");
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
