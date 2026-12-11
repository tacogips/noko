use std::fmt;

use crate::{REDACTED_MARKER, Redactor};

/// Redaction could not preserve a safe response. Callers must suppress the response.
/// CLI callers must never print the input. Resend CLIs use exit code 2 for this failure;
/// other callers must document their own failure exit status.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RedactionFailure;

impl fmt::Display for RedactionFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("response could not be safely redacted")
    }
}

impl std::error::Error for RedactionFailure {}

impl Redactor {
    /// Scrub a complete response to a fixpoint, failing closed if a safe
    /// replacement would destroy the entire response or reconstruct a secret.
    /// Configure the redactor with a minimum length of one for credentials.
    pub fn scrub_response(&self, input: &str) -> Result<String, RedactionFailure> {
        let mut patterns = Vec::new();
        for secret in &self.secrets {
            patterns.push((secret.as_str().to_owned(), true));
            if let Ok(json) = serde_json::to_string(secret.as_str()) {
                patterns.push((json[1..json.len() - 1].to_owned(), false));
            }
        }
        let mut current = input.to_owned();
        // Bound pathological replacement cycles and fail closed on exhaustion.
        for _ in 0..=input.len().saturating_add(1) {
            let mut marked = vec![false; current.len()];
            for (pattern, percent_flexible) in &patterns {
                for start in 0..current.len() {
                    if let Some(end) = match_end(
                        current.as_bytes(),
                        start,
                        pattern.as_bytes(),
                        *percent_flexible,
                    ) {
                        marked[start..end].fill(true);
                    }
                }
            }
            if !marked.iter().any(|v| *v) {
                return Ok(current);
            }
            if patterns.iter().any(|(pattern, flexible)| {
                (0..REDACTED_MARKER.len()).any(|start| {
                    match_end(
                        REDACTED_MARKER.as_bytes(),
                        start,
                        pattern.as_bytes(),
                        *flexible,
                    )
                    .is_some()
                })
            }) {
                return Err(RedactionFailure);
            }
            let mut result = Vec::with_capacity(current.len());
            let mut pos = 0;
            while pos < current.len() {
                if marked[pos] {
                    result.extend_from_slice(REDACTED_MARKER.as_bytes());
                    while pos < current.len() && marked[pos] {
                        pos += 1;
                    }
                } else {
                    result.push(current.as_bytes()[pos]);
                    pos += 1;
                }
            }
            current = String::from_utf8(result).map_err(|_| RedactionFailure)?;
            if current == REDACTED_MARKER {
                return Err(RedactionFailure);
            }
        }
        Err(RedactionFailure)
    }

    /// Scrub serialized JSON while preserving valid JSON and its top-level type.
    pub fn scrub_json_response(&self, input: &str) -> Result<String, RedactionFailure> {
        let original: serde_json::Value =
            serde_json::from_str(input).map_err(|_| RedactionFailure)?;
        let output = self.scrub_response(input)?;
        let value: serde_json::Value =
            serde_json::from_str(&output).map_err(|_| RedactionFailure)?;
        if std::mem::discriminant(&original) != std::mem::discriminant(&value) {
            return Err(RedactionFailure);
        }
        // Canonical serialization exposes secrets hidden by JSON escape spellings,
        // including escaped object keys, before the final safety check.
        let canonical = serde_json::to_string(&value).map_err(|_| RedactionFailure)?;
        let clean = self.scrub_response(&canonical)?;
        let final_value: serde_json::Value =
            serde_json::from_str(&clean).map_err(|_| RedactionFailure)?;
        if std::mem::discriminant(&original) != std::mem::discriminant(&final_value)
            || final_value.as_str() == Some(REDACTED_MARKER)
        {
            return Err(RedactionFailure);
        }
        if clean == canonical {
            Ok(output)
        } else {
            Ok(clean)
        }
    }
}

// A percent escape may replace any byte, including an otherwise unreserved byte.
fn match_end(input: &[u8], start: usize, pattern: &[u8], percent_flexible: bool) -> Option<usize> {
    if pattern.is_empty() {
        return None;
    }
    let mut pos = start;
    for &byte in pattern {
        if percent_flexible && byte == b' ' && input.get(pos) == Some(&b'+') {
            pos += 1;
            continue;
        }
        if percent_flexible && input.get(pos) == Some(&b'%') && pos + 2 < input.len() {
            let high = char::from(input[pos + 1]).to_digit(16);
            let low = char::from(input[pos + 2]).to_digit(16);
            if high
                .zip(low)
                .is_some_and(|(h, l)| h * 16 + l == u32::from(byte))
            {
                pos += 3;
                continue;
            }
        }
        if input.get(pos) != Some(&byte) {
            return None;
        }
        pos += 1;
    }
    Some(pos)
}
