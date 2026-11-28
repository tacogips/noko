use serde_json::{Map, Value};

use crate::{REDACTED_MARKER, Redactor, is_sensitive_key};

impl Redactor {
    /// Recursively redacts sensitive keys and registered literals in string values.
    #[must_use]
    pub fn redact_json(&self, value: &Value) -> Value {
        match value {
            Value::String(text) => Value::String(self.redact_str(text)),
            Value::Array(items) => {
                Value::Array(items.iter().map(|item| self.redact_json(item)).collect())
            }
            Value::Object(fields) => Value::Object(
                fields
                    .iter()
                    .map(|(key, value)| {
                        let value = if is_sensitive_key(key) {
                            Value::String(REDACTED_MARKER.to_owned())
                        } else {
                            self.redact_json(value)
                        };
                        (key.clone(), value)
                    })
                    .collect::<Map<_, _>>(),
            ),
            _ => value.clone(),
        }
    }
}
