//! Canonical JSON shapes shared with Oracle.Codec.
use crate::protocol::OracleError;
use serde_json::{Map, Value};

fn invalid(message: &str) -> OracleError {
    OracleError::Protocol(message.into())
}

pub fn encode_u64(value: u64) -> Value {
    Value::String(value.to_string())
}
pub fn encode_i64(value: i64) -> Value {
    Value::String(value.to_string())
}
pub fn decode_u64(value: &Value) -> Result<u64, OracleError> {
    let text = value
        .as_str()
        .ok_or_else(|| invalid("expected canonical u64 string"))?;
    let number: u64 = text
        .parse()
        .map_err(|_| invalid("expected canonical u64 string"))?;
    if number.to_string() != text {
        return Err(invalid("expected canonical u64 string"));
    }
    Ok(number)
}
pub fn decode_i64(value: &Value) -> Result<i64, OracleError> {
    let text = value
        .as_str()
        .ok_or_else(|| invalid("expected canonical i64 string"))?;
    let number: i64 = text
        .parse()
        .map_err(|_| invalid("expected canonical i64 string"))?;
    if number.to_string() != text {
        return Err(invalid("expected canonical i64 string"));
    }
    Ok(number)
}
pub fn exact_keys<'a>(
    value: &'a Value,
    keys: &[&str],
) -> Result<&'a Map<String, Value>, OracleError> {
    let object = value
        .as_object()
        .ok_or_else(|| invalid("expected object"))?;
    if object.len() != keys.len()
        || keys.iter().any(|key| !object.contains_key(*key))
        || keys
            .iter()
            .enumerate()
            .any(|(i, key)| keys[..i].contains(key))
    {
        return Err(invalid("unexpected or missing object field"));
    }
    Ok(object)
}
pub fn sorted_map(value: &Value) -> Result<Vec<(String, Value)>, OracleError> {
    let entries = value
        .as_array()
        .ok_or_else(|| invalid("expected map array"))?;
    let mut result: Vec<(String, Value)> = Vec::with_capacity(entries.len());
    for entry in entries {
        let pair = entry
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| invalid("expected map entry pair"))?;
        let key = pair[0]
            .as_str()
            .ok_or_else(|| invalid("expected map key string"))?;
        if result
            .last()
            .is_some_and(|(previous, _)| previous.as_str() >= key)
        {
            return Err(invalid("map keys must be strictly sorted"));
        }
        result.push((key.to_owned(), pair[1].clone()));
    }
    Ok(result)
}
pub fn encode_sorted_map(entries: &[(String, Value)]) -> Result<Value, OracleError> {
    let value = Value::Array(
        entries
            .iter()
            .map(|(k, v)| Value::Array(vec![Value::String(k.clone()), v.clone()]))
            .collect(),
    );
    sorted_map(&value)?;
    Ok(value)
}
pub fn enum_kind(value: &Value) -> Result<&str, OracleError> {
    value
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| invalid("expected enum kind"))
}
pub fn decode_except(value: &Value) -> Result<Result<&Value, &Value>, OracleError> {
    let object = value
        .as_object()
        .ok_or_else(|| invalid("expected except object"))?;
    if object.len() != 1 {
        return Err(invalid("expected one except field"));
    }
    if let Some(ok) = object.get("ok") {
        Ok(Ok(ok))
    } else if let Some(error) = object.get("error") {
        Ok(Err(error))
    } else {
        Err(invalid("expected ok or error"))
    }
}
pub fn encode_except(value: Result<Value, Value>) -> Value {
    match value {
        Ok(v) => serde_json::json!({"ok":v}),
        Err(v) => serde_json::json!({"error":v}),
    }
}
pub fn canonical_json(value: &Value) -> String {
    fn sort(value: &Value) -> Value {
        match value {
            Value::Object(map) => {
                let sorted: std::collections::BTreeMap<_, _> =
                    map.iter().map(|(k, v)| (k.clone(), sort(v))).collect();
                Value::Object(sorted.into_iter().collect())
            }
            Value::Array(values) => Value::Array(values.iter().map(sort).collect()),
            _ => value.clone(),
        }
    }
    sort(value).to_string()
}
