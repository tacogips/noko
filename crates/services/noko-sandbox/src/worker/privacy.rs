use serde_json::Value;
use zeroize::Zeroizing;

use super::{MAX_WORKER_RECORD_BYTES, WorkerCredential, WorkerOutput};

// Limit both traversal and repeated substring searches across multiple
// credentials. Exceeding either budget refuses the private result.
const MAX_DEPTH: usize = 128;
const MAX_NODES: usize = 1_048_576;
const MAX_SCAN_BYTES: usize = 8 * MAX_WORKER_RECORD_BYTES;

/// Inspect retained text and rendered JSON scalars before serialization.
/// Matching decoded strings catches wire escapes, including in keys. Also match
/// a credential embedded in its standard JSON-escaped spelling. Even a
/// one-byte literal is checked.
/// This is literal matching, not detection of arbitrary transformations.
pub(super) fn credential_free(output: &WorkerOutput, credentials: &[WorkerCredential]) -> bool {
    if credentials.is_empty() {
        return true;
    }
    let mut escaped = Vec::new();
    let mut escaped_bytes = 0usize;
    for credential in credentials {
        if credential.value.is_empty() {
            return false;
        }
        if credential
            .value
            .bytes()
            .any(|b| b < 0x20 || matches!(b, b'"' | b'\\'))
        {
            let Ok(encoded) = serde_json::to_string(&credential.value) else {
                return false;
            };
            let encoded = Zeroizing::new(encoded);
            escaped_bytes = escaped_bytes.saturating_add(encoded.len());
            if escaped_bytes > MAX_WORKER_RECORD_BYTES {
                return false;
            }
            escaped.push(encoded);
        }
    }
    let needles = credentials
        .iter()
        .map(|credential| credential.value.as_str())
        .chain(escaped.iter().map(|value| &value[1..value.len() - 1]))
        .collect();
    let mut scan = Scan {
        needles,
        text_budget: MAX_SCAN_BYTES,
        nodes: MAX_NODES,
    };
    scan.text(&output.provider)
        && scan.text(&output.model)
        && output
            .when
            .iter()
            .all(|(key, value)| scan.text(key) && scan.boolean(*value))
        && output.usage.as_ref().is_none_or(|usage| {
            [
                usage.input_tokens,
                usage.output_tokens,
                usage.total_tokens,
                usage.cache_read_input_tokens,
                usage.cache_creation_input_tokens,
            ]
            .into_iter()
            .flatten()
            .all(|count| scan.text(&count.to_string()))
        })
        && output
            .payload
            .iter()
            .all(|(key, value)| scan.text(key) && scan.value(value, 1))
}

struct Scan<'a> {
    needles: Vec<&'a str>,
    text_budget: usize,
    nodes: usize,
}

impl Scan<'_> {
    fn boolean(&mut self, value: bool) -> bool {
        self.text(if value { "true" } else { "false" })
    }

    fn text(&mut self, text: &str) -> bool {
        let Some(mut remaining) = self.text_budget.checked_sub(text.len()) else {
            return false;
        };
        for needle in &self.needles {
            let Some(budget) = remaining.checked_sub(1) else {
                return false;
            };
            remaining = budget;
            if needle.len() <= text.len() {
                let Some(budget) = remaining.checked_sub(text.len().saturating_add(needle.len()))
                else {
                    return false;
                };
                remaining = budget;
                if text.contains(needle) {
                    return false;
                }
            }
        }
        self.text_budget = remaining;
        true
    }

    fn value(&mut self, value: &Value, depth: usize) -> bool {
        if depth > MAX_DEPTH || self.nodes == 0 {
            return false;
        }
        self.nodes -= 1;
        match value {
            Value::String(text) => self.text(text),
            Value::Array(values) => values.iter().all(|value| self.value(value, depth + 1)),
            Value::Object(values) => values
                .iter()
                .all(|(key, value)| self.text(key) && self.value(value, depth + 1)),
            Value::Null => self.text("null"),
            Value::Bool(value) => self.boolean(*value),
            Value::Number(value) => self.text(&value.to_string()),
        }
    }
}
