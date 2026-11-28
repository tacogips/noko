//! Restricted, bounded command failure diagnostics schema.
use serde_json::{Map, Value};
use std::collections::BTreeSet;
fn valid_text(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && !s.chars().any(char::is_control)
}
fn exact(m: &Map<String, Value>, keys: &[&str]) -> bool {
    m.len() == keys.len() && keys.iter().all(|key| m.contains_key(*key))
}
/// Check the bounded failure diagnostics schema language.
pub fn valid_schema(value: &Value, depth: usize) -> bool {
    if depth > 8 {
        return false;
    }
    let Some(m) = value.as_object() else {
        return false;
    };
    match m.get("type").and_then(Value::as_str) {
        Some("object") => {
            if !exact(
                m,
                &["type", "properties", "required", "additionalProperties"],
            ) || m.get("additionalProperties") != Some(&Value::Bool(false))
            {
                return false;
            }
            let Some(properties) = m.get("properties").and_then(Value::as_object) else {
                return false;
            };
            let Some(required) = m.get("required").and_then(Value::as_array) else {
                return false;
            };
            if properties.len() > 64 || required.len() > 64 {
                return false;
            }
            let mut seen = BTreeSet::new();
            if required.iter().any(|v| {
                v.as_str()
                    .is_none_or(|s| !properties.contains_key(s) || !seen.insert(s))
            }) {
                return false;
            }
            properties
                .iter()
                .all(|(key, value)| key.len() <= 64 && valid_schema(value, depth + 1))
        }
        Some("array") => {
            exact(m, &["type", "items", "maxItems"])
                && m.get("maxItems")
                    .and_then(Value::as_i64)
                    .is_some_and(|n| (0..=256).contains(&n))
                && m.get("items").is_some_and(|v| valid_schema(v, depth + 1))
        }
        Some("string") => {
            if !exact(m, &["type", "enum"]) {
                return false;
            }
            m.get("enum")
                .and_then(Value::as_array)
                .is_some_and(|choices| {
                    (1..=64).contains(&choices.len())
                        && choices.iter().all(|v| v.as_str().is_some_and(valid_text))
                })
        }
        Some("integer") => {
            let low = m.get("minimum").and_then(Value::as_i64);
            let high = m.get("maximum").and_then(Value::as_i64);
            exact(m, &["type", "minimum", "maximum"])
                && low
                    .zip(high)
                    .is_some_and(|(a, b)| a >= -1_000_000_000 && b <= 1_000_000_000 && a <= b)
        }
        Some("boolean" | "null") => exact(m, &["type"]),
        _ => false,
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn rejects_unbounded_or_open_diagnostics() {
        let valid = json!({"type":"object", "properties":{"status":{"type":"string","enum":["ok"]}}, "required":["status"], "additionalProperties":false});
        assert!(valid_schema(&valid, 0));
        assert!(!valid_schema(&json!({"type":"object"}), 0));
        assert!(!valid_schema(&json!({"type":"string"}), 0));
        assert!(!valid_schema(
            &json!({"type":"array","items":{"type":"boolean"},"maxItems":257}),
            0
        ));
    }
}
