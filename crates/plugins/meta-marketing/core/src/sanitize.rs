//! Credential redaction before output.
/// Remove sensitive JSON fields and registered raw and URL-encoded credentials.
#[must_use]
pub fn sanitize_json(value: &serde_json::Value, credential: &str) -> serde_json::Value {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    if !credential.is_empty() {
        redactor.register_secret(credential);
        let encoded: String = form_urlencoded::byte_serialize(credential.as_bytes()).collect();
        redactor.register_secret(encoded);
    }
    redactor.redact_json(&scrub_meta_keys(value))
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
    #[test]
    fn scrubs_sensitive_fields_and_both_secret_forms() {
        let value = serde_json::json!({"access_token":"something", "text":"a+b a%2Bb"});
        let output = sanitize_json(&value, "a+b").to_string();
        assert!(!output.contains("something"));
        assert!(!output.contains("a+b"));
        assert!(!output.contains("a%2Bb"));
    }
}
