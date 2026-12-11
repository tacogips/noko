//! Remove live bootstrap credentials from persisted and returned evidence.
pub(super) fn text(input: &str, secrets: &[String]) -> String {
    secrets.iter().fold(input.to_owned(), |value, secret| {
        let value = if let Ok(encoded) = serde_json::to_string(secret) {
            value.replace(&encoded[1..encoded.len() - 1], "[REDACTED]")
        } else {
            value
        };
        value.replace(secret, "[REDACTED]")
    })
}

pub(super) fn value(value: &mut serde_json::Value, secrets: &[String]) {
    match value {
        serde_json::Value::String(s) => *s = text(s, secrets),
        serde_json::Value::Array(items) => {
            for item in items {
                self::value(item, secrets);
            }
        }
        serde_json::Value::Object(map) => {
            let original = std::mem::take(map);
            for (key, mut item) in original {
                self::value(&mut item, secrets);
                map.insert(text(&key, secrets), item);
            }
        }
        _ => {}
    }
}

pub(super) fn error(error: crate::ParityError, secrets: &[String]) -> crate::ParityError {
    use crate::ParityError;
    match error {
        ParityError::Invalid(message) => ParityError::Invalid(text(&message, secrets)),
        ParityError::DaemonStartRetry(message) => {
            ParityError::DaemonStartRetry(text(&message, secrets))
        }
        ParityError::Io(error) => ParityError::Io(std::io::Error::new(
            error.kind(),
            text(&error.to_string(), secrets),
        )),
        ParityError::Json(error) => {
            let original = error.to_string();
            let sanitized = text(&original, secrets);
            if original == sanitized {
                ParityError::Json(error)
            } else {
                ParityError::Invalid(sanitized)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn redacts_returned_error_and_preserves_retry_class() {
        let error = error(
            crate::ParityError::DaemonStartRetry("token secret".into()),
            &["secret".into()],
        );
        assert!(matches!(error, crate::ParityError::DaemonStartRetry(_)));
        assert!(!error.to_string().contains("secret"));
    }

    #[test]
    fn redacts_json_escaped_token() {
        let secret = "quoted\"and\\slash";
        let json = serde_json::to_string(secret).unwrap();
        assert_eq!(text(&json, &[secret.into()]), "\"[REDACTED]\"");
    }
}
