//! Replayable oracle observations.
use crate::{
    adapter::{AdapterEntry, AdapterError, AdapterKind},
    canon::canonical_json,
    protocol::OracleRequest,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};

/// A named request, its expected oracle result, and origin.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Vector {
    pub request: OracleRequest,
    pub expected: Value,
    pub provenance: String,
}

/// Compare a result with the appropriate adapter relation.
pub fn matches(entry: &AdapterEntry, args: &Value, expected: &Value) -> Result<bool, String> {
    let (call, relation) = match entry.kind {
        AdapterKind::Direct { call } => (call, None),
        AdapterKind::Relational { call, relation, .. } => (call, Some(relation)),
        AdapterKind::KnownDivergence {
            call,
            relation,
            applies,
            ..
        } => (call, if applies(args) { Some(relation) } else { None }),
        _ => return Err(format!("not runnable: {}/{}", entry.module, entry.function)),
    };
    let actual = match call(args) {
        Ok(value) => value,
        Err(AdapterError::Decode(_) | AdapterError::Domain(_)) => {
            return Ok(expected.get("ok") == Some(&Value::Bool(false)));
        }
        Err(AdapterError::Rust(class)) => {
            return Ok(serde_json::json!({"error": class}) == *expected);
        }
    };
    Ok(relation.map_or(actual == *expected, |compare| {
        compare(args, &actual, expected)
    }))
}

/// Replay every vector and enforce a per-function coverage floor.
pub fn replay_vectors(path: &Path) -> Result<(), String> {
    let contents = fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let entries = crate::adapters::entries();
    let mut counts: BTreeMap<(&str, &str), BTreeSet<String>> = BTreeMap::new();
    let mut previous: Option<(String, u64)> = None;
    let mut mismatches = Vec::new();
    for (line, raw) in contents.lines().enumerate() {
        let vector: Vector =
            serde_json::from_str(raw).map_err(|e| format!("line {}: {e}", line + 1))?;
        let key = (vector.request.function.clone(), vector.request.id);
        if previous.as_ref().is_some_and(|p| p >= &key) {
            return Err(format!("line {} is out of order", line + 1));
        }
        previous = Some(key);
        if vector.provenance != "example"
            && vector.provenance != "boundary"
            && !valid_seed(&vector.provenance)
        {
            return Err(format!("invalid provenance at line {}", line + 1));
        }
        let filename_module = path
            .file_name()
            .and_then(|p| p.to_str())
            .and_then(|p| p.strip_suffix(".jsonl"))
            .ok_or("invalid vector filename")?;
        if vector.request.module != filename_module {
            return Err(format!("module mismatch at line {}", line + 1));
        }
        let entry = entries
            .iter()
            .find(|e| e.module == vector.request.module && e.function == vector.request.function)
            .ok_or_else(|| format!("unknown entry at line {}", line + 1))?;
        match matches(entry, &vector.request.args, &vector.expected) {
            Ok(true) => {}
            result => mismatches.push(format!(
                "mismatch at line {}: {}/{} args {} expected {}: {:?}",
                line + 1,
                entry.module,
                entry.function,
                vector.request.args,
                vector.expected,
                result
            )),
        }
        if !counts
            .entry((entry.module, entry.function))
            .or_default()
            .insert(canonical_json(&vector.request.args))
        {
            return Err(format!("duplicate args at line {}", line + 1));
        }
    }
    let module = path
        .file_name()
        .and_then(|p| p.to_str())
        .and_then(|p| p.strip_suffix(".jsonl"))
        .ok_or("invalid vector filename")?;
    for entry in entries.iter().filter(|e| {
        e.module == module
            && matches!(
                e.kind,
                AdapterKind::Direct { .. }
                    | AdapterKind::Relational { .. }
                    | AdapterKind::KnownDivergence { .. }
            )
    }) {
        let inputs = counts
            .get(&(entry.module, entry.function))
            .cloned()
            .unwrap_or_default();
        let domain = crate::r#gen::exhaustive_domain(entry.module, entry.function);
        let size = crate::r#gen::exhaustive_domain_size(entry.module, entry.function);
        if let Err(error) = check_floor(entry.module, entry.function, &inputs, size, domain) {
            mismatches.push(error);
        }
    }
    if mismatches.is_empty() {
        Ok(())
    } else {
        Err(mismatches.join("\n"))
    }
}

fn check_floor(
    module: &str,
    function: &str,
    inputs: &BTreeSet<String>,
    size: Option<usize>,
    domain: Option<Vec<Value>>,
) -> Result<(), String> {
    if let Some(size) = size {
        let domain = domain.ok_or_else(|| {
            format!("{module}/{function} declares a size without an exhaustive domain")
        })?;
        let domain: BTreeSet<_> = domain.iter().map(canonical_json).collect();
        if domain.len() != size {
            return Err(format!(
                "{module}/{function} declares domain size {size}, but supplies {} distinct values",
                domain.len()
            ));
        }
        if inputs != &domain {
            return Err(format!(
                "{module}/{function} vectors do not equal the declared domain ({} missing, {} outside)",
                domain.difference(inputs).count(),
                inputs.difference(&domain).count()
            ));
        }
    } else if inputs.len() < 200 {
        return Err(format!(
            "{module}/{function} has {} vectors, requires 200",
            inputs.len()
        ));
    }
    Ok(())
}

fn valid_seed(value: &str) -> bool {
    let Some((seed, index)) = value.strip_prefix("seed:").and_then(|v| v.split_once('#')) else {
        return false;
    };
    seed.len() == 32
        && seed
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        && !index.is_empty()
        && index.bytes().all(|b| b.is_ascii_digit())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn domain(_: &Value) -> Result<Value, AdapterError> {
        Err(AdapterError::Domain("rust domain error".into()))
    }

    fn success(_: &Value) -> Result<Value, AdapterError> {
        Ok(json!(true))
    }

    fn rust_error(_: &Value) -> Result<Value, AdapterError> {
        Err(AdapterError::Rust("class".into()))
    }

    #[test]
    fn exhaustive_floor_rejects_outside_values_even_with_matching_count() {
        let domain = vec![json!({"value": false}), json!({"value": true})];
        let inputs = [
            canonical_json(&domain[0]),
            canonical_json(&json!({"value": 1})),
        ]
        .into_iter()
        .collect();
        assert!(check_floor("test", "test", &inputs, Some(2), Some(domain)).is_err());
    }

    #[test]
    fn rejection_matches_outcome_and_rust_errors_match_exactly() {
        let mut entry = AdapterEntry {
            module: "test",
            function: "test",
            kind: AdapterKind::Direct { call: domain },
        };
        let expected = json!({"ok": false, "error": "oracle decoder text"});
        assert_eq!(matches(&entry, &json!({}), &expected), Ok(true));
        entry.kind = AdapterKind::Direct { call: success };
        assert_eq!(matches(&entry, &json!({}), &expected), Ok(false));
        entry.kind = AdapterKind::Direct { call: rust_error };
        assert_eq!(
            matches(&entry, &json!({}), &json!({"error": "class"})),
            Ok(true)
        );
        assert_eq!(
            matches(&entry, &json!({}), &json!({"error": "other"})),
            Ok(false)
        );
    }
}
