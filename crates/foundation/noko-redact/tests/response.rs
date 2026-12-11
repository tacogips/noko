use noko_redact::{REDACTED_MARKER, Redactor};
use proptest::prelude::*;

fn redactor(secrets: &[&str]) -> Redactor {
    let mut redactor = Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_secret(*secret);
    }
    redactor
}

#[test]
fn removes_overlapping_adjacent_and_encoded_secrets_to_fixpoint() {
    let redactor = redactor(&["abc", "bcd", "a/b"]);
    let output = redactor
        .scrub_response("prefix abcdbcd %61%2fb suffix")
        .unwrap();
    assert!(!output.contains("abc"));
    assert!(!output.contains("bcd"));
    assert!(!output.contains("%61%2fb"));
    assert_eq!(redactor.scrub_response(&output).unwrap(), output);
}

#[test]
fn reports_failure_for_destroyed_or_marker_reconstructed_output() {
    assert!(redactor(&["secret"]).scrub_response("secret").is_err());
    assert!(
        redactor(&["REDACTED"])
            .scrub_response("prefix REDACTED suffix")
            .is_err()
    );
    assert!(
        redactor(&["null", "0", "1"])
            .scrub_json_response("{\"value\":null,\"id\":0}")
            .is_err()
    );
    assert!(
        redactor(&["n", "0", "1"])
            .scrub_json_response("null")
            .is_err()
    );
}

#[test]
fn exact_registration_includes_whitespace_credentials() {
    let mut redactor = Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(" ");
    let output = redactor.scrub_response("a b").unwrap();
    assert!(!output.contains(' '));
    assert_eq!(redactor.scrub_response(&output).unwrap(), output);
}

proptest! {
    #[test]
    fn successful_scrub_is_a_fixpoint_and_never_contains_the_secret(
        secret in "[a-z]{1,12}", prefix in "[A-Z]{0,12}", suffix in "[A-Z]{0,12}"
    ) {
        let redactor = redactor(&[&secret]);
        let input = format!("{prefix}{secret}{secret}{suffix}");
        if let Ok(output) = redactor.scrub_response(&input) {
            prop_assert!(!output.contains(&secret));
            prop_assert_eq!(redactor.scrub_response(&output).unwrap(), output);
        }
    }
}

#[test]
fn preserves_valid_json_for_string_values() {
    let output = redactor(&["secret"])
        .scrub_json_response(r#"{"value":"secret"}"#)
        .unwrap();
    assert_eq!(output, format!(r#"{{"value":"{REDACTED_MARKER}"}}"#));
}

#[test]
fn scrubs_alternate_json_escapes_in_values_and_keys() {
    let r = redactor(&["a/b"]);
    for input in [
        r#"{"v":"a\/b"}"#,
        r#"{"a\u002fb":"ok"}"#,
        r#"{"v":"\u0061/b"}"#,
    ] {
        let output = r.scrub_json_response(input).unwrap();
        let value: serde_json::Value = serde_json::from_str(&output).unwrap();
        assert!(!value.to_string().contains("a/b"));
    }
    assert!(
        redactor(&["secret"])
            .scrub_json_response(r#""secret""#)
            .is_err()
    );
}

#[test]
fn scrubs_mixed_form_and_percent_encoded_secrets() {
    let output = redactor(&["a+b c"])
        .scrub_response("before a%2Bb+c after")
        .unwrap();
    assert_eq!(output, "before [REDACTED] after");
}
