//! Credential redaction before output.
/// Remove sensitive fields and credentials, failing closed if JSON cannot be preserved.
pub fn sanitize_json(
    value: &serde_json::Value,
    credential: &str,
) -> Result<serde_json::Value, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(credential);
    let mut value = scrub_meta_keys(value);
    value.sort_all_objects();
    let input = serde_json::to_string(&value).map_err(|_| noko_redact::RedactionFailure)?;
    let output = redactor.scrub_json_response(&input)?;
    serde_json::from_str(&output).map_err(|_| noko_redact::RedactionFailure)
}

fn scrub_meta_keys(value: &serde_json::Value) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => serde_json::Value::Object(
            map.iter()
                .map(|(key, value)| {
                    let normalized = key.to_ascii_lowercase().replace(['_', '-'], "");
                    let sensitive = matches!(
                        normalized.as_str(),
                        "accesstoken"
                            | "clientsecret"
                            | "appsecretproof"
                            | "apikey"
                            | "code"
                            | "signedrequest"
                            | "inputtoken"
                    );
                    (
                        key.clone(),
                        if sensitive {
                            serde_json::Value::String("[REDACTED]".into())
                        } else {
                            scrub_meta_keys(value)
                        },
                    )
                })
                .collect(),
        ),
        serde_json::Value::Array(items) => {
            serde_json::Value::Array(items.iter().map(scrub_meta_keys).collect())
        }
        _ => value.clone(),
    }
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
            let value = serde_json::json!({"value": input});
            let output = sanitize_json(&value, &secret).expect("safe response").to_string();
            proptest::prop_assert!(!output.contains(&secret));
            for scalar in ["null", "0", "1"] {
                let value = serde_json::json!({"value": format!("prefix:{scalar}{scalar}:suffix")});
                let result = sanitize_json(&value, scalar).expect("safe scalar response").to_string();
                proptest::prop_assert!(!result.contains(scalar));
            }
        }
        #[test]
        fn repeated_credentials_are_removed(secret in "[a-z]{6,12}") {
            let value = serde_json::json!({"value": format!("before:{secret}{secret}:after")});
            let output = sanitize_json(&value, &secret).expect("safe JSON").to_string();
            proptest::prop_assert!(!output.contains(&secret));
        }
    }
    #[test]
    fn scrubs_credentials_and_fails_closed_on_marker() {
        let value = serde_json::json!({"access_token":"something", "text":"a+b a%2Bb"});
        let output = sanitize_json(&value, "a+b").unwrap().to_string();
        assert!(!output.contains("something"));
        assert!(!output.contains("a+b"));
        assert!(!output.contains("a%2Bb"));
        assert!(sanitize_json(&serde_json::json!({"value":"REDACTED"}), "REDACTED").is_err());
        for secret in ["null", "0", "1"] {
            let output = sanitize_json(
                &serde_json::json!({"value":format!("before {secret}{secret} after")}),
                secret,
            );
            if let Ok(output) = output {
                assert!(!output.to_string().contains(secret));
            }
        }
    }
}
