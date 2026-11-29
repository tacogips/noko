//! Scrub credentials before displaying diagnostics.

/// Redact the active credential and Resend-shaped tokens, including mixed
/// percent-encoded spellings. Run this before truncating diagnostic output.
#[must_use]
pub fn redact(input: &str, active_key: Option<&str>) -> String {
    let raw = input.as_bytes();
    let mut decoded = Vec::new();
    let mut spans = Vec::new();
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == b'%'
            && i + 2 < raw.len()
            && let (Some(a), Some(b)) = (hex(raw[i + 1]), hex(raw[i + 2]))
        {
            decoded.push(a * 16 + b);
            spans.push((i, i + 3));
            i += 3;
            continue;
        }
        decoded.push(raw[i]);
        spans.push((i, i + 1));
        i += 1;
    }
    let mut hidden = vec![false; raw.len()];
    if let Some(key) = active_key.filter(|s| !s.is_empty()) {
        let needle = key.as_bytes();
        for start in 0..decoded.len().saturating_sub(needle.len()).saturating_add(1) {
            if decoded.get(start..start + needle.len()) == Some(needle) {
                hide(&mut hidden, &spans, start, start + needle.len());
            }
        }
    }
    let mut start = 0;
    while start + 3 <= decoded.len() {
        if decoded[start..].starts_with(b"re_") || decoded[start..].starts_with(b"whsec_") {
            let prefix = if decoded[start..].starts_with(b"whsec_") {
                6
            } else {
                3
            };
            let mut end = start + prefix;
            while end < decoded.len()
                && (decoded[end].is_ascii_alphanumeric() || matches!(decoded[end], b'_' | b'-'))
            {
                end += 1;
            }
            if end > start + prefix {
                hide(&mut hidden, &spans, start, end);
            }
            start = end;
        } else {
            start += 1;
        }
    }
    let mut output = Vec::with_capacity(raw.len());
    let mut index = 0;
    while index < raw.len() {
        if hidden[index] {
            output.extend_from_slice(b"[REDACTED]");
            while index < raw.len() && hidden[index] {
                index += 1;
            }
        } else {
            output.push(raw[index]);
            index += 1;
        }
    }
    String::from_utf8(output).unwrap_or_else(|_| "[REDACTED]".to_owned())
}

fn hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
fn hide(hidden: &mut [bool], spans: &[(usize, usize)], start: usize, end: usize) {
    hidden[spans[start].0..spans[end - 1].1].fill(true);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scrubs_active_and_encoded_resend_tokens() {
        let output = redact("custom/key custom%2Fkey %72e_%61bc123", Some("custom/key"));
        assert!(!output.contains("custom"));
        assert!(!output.contains("abc123"));
    }
}

/// Return provider JSON with input credentials scrubbed. Issued secrets are
/// retained only on a successful corresponding creation unless suppressed.
/// Original bytes are retained when no redaction is required.
#[must_use]
pub fn stdout_json(
    raw: &str,
    active_key: Option<&str>,
    operation: &str,
    success: bool,
    redact_issued: bool,
) -> String {
    let Ok(mut value) = serde_json::from_str::<serde_json::Value>(raw) else {
        return redact(raw, active_key);
    };
    let permit = success && !redact_issued;
    let mut changed = false;
    scrub_value(&mut value, active_key, operation, permit, &mut changed);
    if changed {
        serde_json::to_string(&value).unwrap_or_else(|_| "[REDACTED]".into())
    } else {
        raw.to_owned()
    }
}

fn scrub_value(
    value: &mut serde_json::Value,
    active: Option<&str>,
    operation: &str,
    permit: bool,
    changed: &mut bool,
) {
    match value {
        serde_json::Value::Object(map) => {
            let old = std::mem::take(map);
            for (key, mut child) in old {
                let permitted = permit
                    && ((operation == "api-keys create" && key == "token")
                        || (operation == "webhooks create" && key == "signing_secret"));
                let issued = key == "token" || key == "signing_secret";
                if issued && !permitted {
                    child = serde_json::Value::String("[REDACTED]".into());
                    *changed = true;
                } else if permitted {
                    if let Some(text) = child.as_str() {
                        // The active input key remains forbidden even when echoed as an issued secret.
                        if active.is_some_and(|key| !key.is_empty() && contains_decoded(text, key))
                        {
                            child = serde_json::Value::String("[REDACTED]".into());
                            *changed = true;
                        }
                    } else {
                        scrub_value(&mut child, active, operation, false, changed);
                    }
                } else {
                    scrub_value(&mut child, active, operation, permit, changed);
                }
                let safe_key = redact(&key, active);
                *changed |= safe_key != key;
                map.insert(safe_key, child);
            }
        }
        serde_json::Value::Array(values) => {
            for child in values {
                scrub_value(child, active, operation, permit, changed);
            }
        }
        serde_json::Value::String(text) => {
            let clean = redact(text, active);
            *changed |= clean != *text;
            *text = clean;
        }
        _ => {}
    }
}

#[cfg(test)]
mod output_tests {
    use super::*;
    #[test]
    fn issued_secret_only_on_successful_matching_creation() {
        let input = r#"{ "token": "re_issued", "other": "input-secret" }"#;
        let safe = stdout_json(input, Some("input-secret"), "api-keys create", true, false);
        assert!(safe.contains("re_issued"));
        assert!(!safe.contains("input-secret"));
        for (operation, success, suppress) in [
            ("api-keys create", false, false),
            ("api-keys create", true, true),
            ("emails get", true, false),
        ] {
            let output = stdout_json(input, Some("input-secret"), operation, success, suppress);
            assert!(!output.contains("re_issued"));
            assert!(!output.contains("input-secret"));
        }
        let webhook = r#"{ "signing_secret": "whsec_issued" }"#;
        assert_eq!(
            stdout_json(webhook, None, "webhooks create", true, false),
            webhook
        );
        assert!(
            !stdout_json(webhook, None, "webhooks create", true, true).contains("whsec_issued")
        );
    }
}

fn contains_decoded(text: &str, key: &str) -> bool {
    let bytes = text.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%'
            && index + 2 < bytes.len()
            && let (Some(a), Some(b)) = (hex(bytes[index + 1]), hex(bytes[index + 2]))
        {
            decoded.push(a * 16 + b);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    decoded
        .windows(key.len())
        .any(|window| window == key.as_bytes())
}
