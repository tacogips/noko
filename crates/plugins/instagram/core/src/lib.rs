#![forbid(unsafe_code)]

pub mod config;
pub mod transport;

use zeroize::Zeroizing;

/// A secret reference deliberately excludes inline literal secrets.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SecretRef {
    Env(String),
    Kinko(String),
}

impl SecretRef {
    /// Parse a nonempty secret reference, rejecting literal values.
    pub fn parse(value: &str) -> Result<Self, &'static str> {
        let (kind, name) = value.split_once(':').ok_or("CONFIG_INVALID")?;
        if name.is_empty() {
            return Err("CONFIG_INVALID");
        }
        match kind {
            "env" => Ok(Self::Env(name.to_owned())),
            "kinko" => Ok(Self::Kinko(name.to_owned())),
            _ => Err("CONFIG_INVALID"),
        }
    }
}

/// Secret retrieval is injected to avoid ambient environment access in libraries.
pub trait SecretResolver {
    fn resolve(&self, secret: &SecretRef) -> Result<Zeroizing<String>, String>;
}

/// Safely scrub registered secrets, failing closed when the output cannot be preserved.
pub fn redact(message: &str, secrets: &[&str]) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_exact_secret(*secret);
    }
    redactor.scrub_response(message)
}

/// Scrub a structured provider response using the active credentials.
pub fn redact_json(
    value: &serde_json::Value,
    secrets: &[&str],
) -> Result<serde_json::Value, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_exact_secret(*secret);
    }
    let input = serde_json::to_string(value).map_err(|_| noko_redact::RedactionFailure)?;
    let output = redactor.scrub_json_response(&input)?;
    serde_json::from_str(&output).map_err(|_| noko_redact::RedactionFailure)
}

/// Cursor characters are restricted to the documented safe alphabet.
pub fn safe_cursor(cursor: &str) -> bool {
    !cursor.is_empty()
        && cursor.len() <= 4096
        && cursor
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'=' | b'-'))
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
            let output = redact(&input, &[&secret, &overlap]).expect("safe response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlap));
            for scalar in ["null", "0", "1"] {
                let result = redact(&format!("prefix:{scalar}{scalar}:suffix"), &[scalar]).expect("safe scalar response");
                proptest::prop_assert!(!result.contains(scalar));
            }
        }
        #[test]
        fn redaction_removes_all_configured_tokens(
            message in "[a-z]{1,40}", secret in "[a-z]{3,10}"
        ) {
            let input = format!("prefix:{message}:{secret}:suffix");
            let output = redact(&input, &[&secret]).expect("safe replacement");
            proptest::prop_assert!(!output.contains(&secret));
        }
    }
    #[test]
    fn overlapping_repeated_and_marker_secrets_fail_closed_or_are_scrubbed() {
        let output = redact("before:secretsecret:after", &["secret", "ecret"]).expect("safe");
        assert!(!output.contains("secret"));
        assert!(redact("before:secret:after", &["REDACTED", "secret"]).is_err());
        for secret in ["null", "0", "1"] {
            let input = format!("before:{secret}{secret}:after");
            let output = redact(&input, &[secret]).expect("safe");
            assert!(!output.contains(secret));
        }
    }
    #[test]
    fn structured_provider_output_scrubs_credentials_and_fails_closed() {
        let value = serde_json::json!({"credential":"before a/b after", "paging":{"next":"a%2Fb"}});
        let safe = redact_json(&value, &["a/b"]).unwrap().to_string();
        assert!(!safe.contains("a/b") && !safe.contains("a%2Fb"));
        assert!(redact_json(&serde_json::json!({"value":"REDACTED"}), &["REDACTED"]).is_err());
    }
    #[test]
    fn references_and_cursors_are_fail_closed() {
        assert!(SecretRef::parse("literal:tok").is_err());
        assert!(SecretRef::parse("env:NAME").is_ok());
        assert!(SecretRef::parse("kinko:").is_err());
        assert!(safe_cursor("AB_=-9"));
        assert!(!safe_cursor("a/b"));
        assert_eq!(
            redact("abc abc", &["abc"]).unwrap(),
            "[REDACTED] [REDACTED]"
        );
        assert!(redact("abcdef", &["abc", "abcdef"]).is_err());
    }
}
