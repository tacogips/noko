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
        result = result.replace(secret, REDACTED);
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
#[must_use]
pub fn sanitize_diagnostic(raw: &[u8], secrets: &[&str]) -> String {
    if raw.len() > LIMIT {
        return REDACTED.into();
    }
    let Ok(mut value) = serde_json::from_slice::<Value>(raw) else {
        return REDACTED.into();
    };
    scrub_value(&mut value, 0, secrets);
    serde_json::to_string(&value).unwrap_or_else(|_| REDACTED.into())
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

    #[test]
    fn bounded_diagnostics_hide_secrets() {
        let input = br#"{"access_token":"abc","nested":{"message":"Bearer xyz secret"},"private_key":"key"}"#;
        let output = sanitize_diagnostic(input, &["secret"]);
        assert!(
            !output.contains("abc")
                && !output.contains("xyz")
                && !output.contains("secret\"")
                && !output.contains("key\"}")
        );
        assert_eq!(sanitize_diagnostic(&vec![b'a'; LIMIT + 1], &[]), REDACTED);
        assert_eq!(sanitize_diagnostic(b"not json", &[]), REDACTED);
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
