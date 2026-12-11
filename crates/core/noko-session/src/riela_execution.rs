//! Conversion of expanded Riela 0.3.13 execution records.
//!
//! This conversion accepts the expanded status representation, not the SQLite
//! JSONB payload graph. Callers must resolve payload references first.

use crate::model::StepExecution;
use serde_json::{Value, json};

/// Convert a fully expanded Riela execution record to the session model.
///
/// Unknown or malformed lifecycle states and missing required fields fail
/// deserialization. The original record is retained in metadata for inspection.
pub fn from_expanded_riela(value: &Value) -> Result<StepExecution, serde_json::Error> {
    if !value.get("inputSnapshot").is_some_and(Value::is_object) {
        return Err(serde::de::Error::custom("missing expanded input snapshot"));
    }
    if value
        .get("acceptedOutput")
        .is_some_and(|output| output.get("payload").is_none())
    {
        return Err(serde::de::Error::custom(
            "missing expanded accepted output payload",
        ));
    }
    let status = value.get("status").cloned().unwrap_or(Value::Null);
    let terminal = matches!(
        status.as_str(),
        Some("completed" | "failed" | "cancelled" | "skipped")
    );
    let output = value
        .get("acceptedOutput")
        .and_then(|output| output.get("payload"))
        .cloned();
    let translated = json!({
        "executionId": value.get("executionId"),
        "stepId": value.get("stepId"),
        "nodeId": value.get("nodeId"),
        "attempt": value.get("attempt"),
        "status": status,
        "failureKind": null,
        "failureReason": value.get("failureReason"),
        "inputSnapshot": value.get("inputSnapshot"),
        "acceptedOutput": output,
        "outputDigest": null,
        "startedAt": value.get("createdAt"),
        "completedAt": if terminal { value.get("updatedAt") } else { None },
        "tokens": 0,
        "cost": 0,
        "durationMs": 0,
        "backend": value.get("backend"),
        "metadata": { "rielaExecution": value },
    });
    serde_json::from_value(translated)
}

/// Expand Riela payload references using a caller-supplied, root-scoped lookup.
///
/// The lookup must verify the authenticity of payloads before returning them.
/// Cycles, missing payloads, malformed references, and excessive nesting fail
/// closed; no partially expanded value is returned.
pub fn expand_payload_refs(
    value: &Value,
    lookup: &impl Fn(&str) -> Option<Value>,
) -> Result<Value, String> {
    fn expand(
        value: &Value,
        lookup: &impl Fn(&str) -> Option<Value>,
        active: &mut std::collections::HashSet<String>,
        depth: usize,
    ) -> Result<Value, String> {
        if depth > 128 {
            return Err("Riela payload nesting limit exceeded".into());
        }
        match value {
            Value::Object(map) if map.contains_key("$rielaPayloadRef") => {
                let digest = map
                    .get("$rielaPayloadRef")
                    .and_then(Value::as_str)
                    .filter(|digest| map.len() == 1 && !digest.is_empty())
                    .ok_or("invalid Riela payload reference")?;
                if !active.insert(digest.to_owned()) {
                    return Err("cyclic Riela payload reference".into());
                }
                let result = lookup(digest)
                    .ok_or_else(|| "missing Riela payload".to_owned())
                    .and_then(|payload| expand(&payload, lookup, active, depth + 1));
                active.remove(digest);
                result
            }
            Value::Object(map) => map
                .iter()
                .map(|(key, value)| {
                    expand(value, lookup, active, depth + 1).map(|value| (key.clone(), value))
                })
                .collect::<Result<serde_json::Map<_, _>, _>>()
                .map(Value::Object),
            Value::Array(values) => values
                .iter()
                .map(|value| expand(value, lookup, active, depth + 1))
                .collect::<Result<Vec<_>, _>>()
                .map(Value::Array),
            _ => Ok(value.clone()),
        }
    }
    expand(value, lookup, &mut std::collections::HashSet::new(), 0)
}
