use serde_json::{Value, json};

use crate::OcrCapability;

const LIMIT: usize = 1024 * 1024;
const REDACTED: &str = "[REDACTED]";

fn sensitive_key(key: &str) -> bool {
    let normalized: String = key
        .chars()
        .filter(|c| *c != '_' && *c != '-')
        .flat_map(char::to_lowercase)
        .collect();
    matches!(
        normalized.as_str(),
        "authorization"
            | "proxyauthorization"
            | "cookie"
            | "token"
            | "accesstoken"
            | "refreshtoken"
            | "secret"
            | "password"
            | "apikey"
            | "privatekey"
            | "clientsecret"
            | "pairingcode"
    )
}

fn scrub_text(text: &str, secrets: &[&str]) -> String {
    let mut result = text.to_owned();
    for secret in secrets.iter().filter(|s| !s.is_empty()) {
        for pattern in secret_patterns(secret) {
            result = pattern.replace_all(&result, REDACTED).into_owned();
        }
    }
    let Ok(bearer) = regex::Regex::new(r#"(?i)bearer\s+[^\s"']+"#) else {
        return REDACTED.into();
    };
    result = bearer
        .replace_all(&result, "Bearer [REDACTED]")
        .into_owned();
    let Ok(pem) = regex::Regex::new(r"(?s)-----BEGIN [^-\r\n]+-----.*?-----END [^-\r\n]+-----")
    else {
        return REDACTED.into();
    };
    result = pem.replace_all(&result, REDACTED).into_owned();
    if result.contains("-----BEGIN ") {
        return REDACTED.into();
    }
    result
}

fn secret_patterns(secret: &str) -> Vec<regex::Regex> {
    let encoded: String = url::form_urlencoded::byte_serialize(secret.as_bytes()).collect();
    [
        secret.to_owned(),
        encoded.clone(),
        encoded.replace('+', "%20"),
    ]
    .iter()
    .map(|value| {
        let mut pattern = String::new();
        let mut chars = value.chars();
        while let Some(ch) = chars.next() {
            if ch == '%' {
                pattern.push_str("(?i:%");
                for escaped in chars.by_ref().take(2) {
                    pattern.push_str(&regex::escape(&escaped.to_string()));
                }
                pattern.push(')');
            } else {
                pattern.push_str(&regex::escape(&ch.to_string()));
            }
        }
        regex::Regex::new(&pattern).expect("escaped credential regex")
    })
    .collect()
}

fn scrub_value(value: &mut Value, depth: usize, secrets: &[&str]) {
    if depth >= 32 {
        *value = Value::String(REDACTED.into());
        return;
    }
    match value {
        Value::String(text) => *text = scrub_text(text, secrets),
        Value::Array(values) => values
            .iter_mut()
            .for_each(|v| scrub_value(v, depth + 1, secrets)),
        Value::Object(values) => {
            for (key, value) in values {
                if sensitive_key(key) {
                    *value = Value::String(REDACTED.into());
                } else {
                    scrub_value(value, depth + 1, secrets);
                }
            }
        }
        _ => {}
    }
}

/// Sanitize bounded diagnostics, refusing to echo malformed or oversized input.
pub fn sanitize_diagnostic(
    raw: &[u8],
    secrets: &[&str],
) -> Result<String, noko_redact::RedactionFailure> {
    if raw.is_empty() || raw.len() > LIMIT {
        return Err(noko_redact::RedactionFailure);
    }
    let raw = std::str::from_utf8(raw).map_err(|_| noko_redact::RedactionFailure)?;
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_secret(*secret);
    }
    let clean = redactor.scrub_json_response(raw)?;
    let mut value: Value =
        serde_json::from_str(&clean).map_err(|_| noko_redact::RedactionFailure)?;
    scrub_value(&mut value, 0, &[]);
    let output = serde_json::to_string(&value).map_err(|_| noko_redact::RedactionFailure)?;
    redactor.scrub_json_response(&output)
}

/// Wrap valid JSON without reserializing the provider response.
pub fn success_envelope(raw: &str) -> Result<String, serde_json::Error> {
    let _: Value = serde_json::from_str(raw)?;
    Ok(format!(r#"{{"data":{raw}}}"#))
}

/// Create an error envelope. Mutation failures after dispatch have unknown outcome.
#[must_use]
pub fn error_envelope(
    capability: OcrCapability,
    transport_or_server_failure: bool,
    message: &str,
) -> Value {
    let unknown = capability != OcrCapability::Reader && transport_or_server_failure;
    json!({"error": {"message": scrub_text(message, &[]), "outcomeUnknown": unknown}})
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    proptest! {
        #[test]
        fn generated_diagnostic_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlap = &secret[1..];
            let input = serde_json::json!({"message": format!("prefix:{secret}{secret}{overlap}:suffix")}).to_string();
            let output = sanitize_diagnostic(input.as_bytes(), &[&secret, overlap]).expect("safe response");
            prop_assert!(!output.contains(&secret));
            prop_assert!(!output.contains(overlap));
            for scalar in ["null", "0", "1"] {
                let input = serde_json::json!({"message": format!("prefix:{scalar}{scalar}:suffix")}).to_string();
                let output = sanitize_diagnostic(input.as_bytes(), &[scalar]).expect("safe scalar string");
                prop_assert!(!output.contains(scalar));
            }
            let failure = sanitize_diagnostic(br#"{"message":"REDACTED"}"#, &["REDACTED"]);
            prop_assert!(failure.is_err());
        }
    }

    proptest! {
        #[test]
        fn generated_diagnostics_do_not_expose_repeated_secrets(secret in "[a-z]{3,12}") {
            let raw = serde_json::json!({"message": format!("{secret}{secret}{secret}")}).to_string();
            let clean = sanitize_diagnostic(raw.as_bytes(), &[&secret]).unwrap();
            prop_assert!(!clean.contains(&secret));
        }
    }

    #[test]
    fn diagnostics_fail_closed_or_redact_secrets() {
        let output = sanitize_diagnostic(
            br#"{"message":"Bearer xyz secret","token":"abc"}"#,
            &["secret"],
        )
        .unwrap();
        assert!(!output.contains("secret"));
        assert!(!output.contains("xyz"));
        assert!(!output.contains("abc"));
        for secret in ["REDACTED", "0", "1", "null"] {
            let raw = format!(r#"{{"message":"{secret}","number":0,"one":1,"nullValue":null}}"#);
            assert!(sanitize_diagnostic(raw.as_bytes(), &[secret]).is_err());
        }
        assert!(sanitize_diagnostic(b"", &[]).is_err());
        assert!(sanitize_diagnostic(b"not json", &[]).is_err());
        assert!(sanitize_diagnostic(&vec![b'a'; LIMIT + 1], &[]).is_err());
    }

    #[test]
    fn success_keeps_response_bytes() {
        assert_eq!(
            success_envelope("{ \"value\":  1 }").unwrap(),
            "{\"data\":{ \"value\":  1 }}"
        );
        assert!(success_envelope("invalid").is_err());
    }

    #[test]
    fn mutation_failure_is_unknown() {
        assert_eq!(
            error_envelope(OcrCapability::Writer, true, "failed")["error"]["outcomeUnknown"],
            true
        );
        assert_eq!(
            error_envelope(OcrCapability::Deleter, true, "failed")["error"]["outcomeUnknown"],
            true
        );
        assert_eq!(
            error_envelope(OcrCapability::Reader, true, "failed")["error"]["outcomeUnknown"],
            false
        );
        assert_eq!(
            error_envelope(OcrCapability::Writer, false, "failed")["error"]["outcomeUnknown"],
            false
        );
    }
}
