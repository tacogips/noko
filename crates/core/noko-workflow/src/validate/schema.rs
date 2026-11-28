//! Bounded structural preflight for the supported output-schema dialect.

use super::{ValidationIssue, issue};
use serde_json::Value;

const KEYS: &[&str] = &[
    "$schema",
    "title",
    "description",
    "type",
    "properties",
    "required",
    "additionalProperties",
    "items",
    "enum",
    "const",
    "minLength",
    "maxLength",
    "pattern",
    "minimum",
    "maximum",
    "minItems",
    "maxItems",
    "uniqueItems",
    "anyOf",
    "oneOf",
    "allOf",
];
const TYPES: &[&str] = &[
    "null", "boolean", "object", "array", "number", "integer", "string",
];

fn check_node(value: &Value, path: &str, depth: usize) -> Result<(), ValidationIssue> {
    if depth > 128 {
        return Err(issue(
            path,
            "schemaDepth",
            "output schema nesting exceeds limit",
        ));
    }
    let object = value
        .as_object()
        .ok_or_else(|| issue(path, "type", "schema node must be an object"))?;
    for key in object.keys() {
        if !KEYS.contains(&key.as_str()) {
            return Err(issue(
                &format!("{path}/{key}"),
                "unknownKeyword",
                "unsupported output schema keyword",
            ));
        }
    }
    for key in ["$schema", "title", "description", "pattern"] {
        if object.get(key).is_some_and(|value| !value.is_string()) {
            return Err(issue(&format!("{path}/{key}"), "type", "expected string"));
        }
    }
    if let Some(value) = object.get("type") {
        let valid = match value {
            Value::String(value) => TYPES.contains(&value.as_str()),
            Value::Array(values) => {
                !values.is_empty()
                    && values
                        .iter()
                        .all(|value| value.as_str().is_some_and(|value| TYPES.contains(&value)))
            }
            _ => false,
        };
        if !valid {
            return Err(issue(
                &format!("{path}/type"),
                "invalidType",
                "invalid schema type",
            ));
        }
    }
    if let Some(value) = object.get("properties") {
        let properties = value
            .as_object()
            .ok_or_else(|| issue(&format!("{path}/properties"), "type", "expected object"))?;
        for (key, value) in properties {
            check_node(
                value,
                &format!(
                    "{path}/properties/{}",
                    key.replace('~', "~0").replace('/', "~1")
                ),
                depth + 1,
            )?;
        }
    }
    if let Some(value) = object.get("required")
        && !value.as_array().is_some_and(|values| {
            values
                .iter()
                .all(|value| value.as_str().is_some_and(|value| !value.is_empty()))
        })
    {
        return Err(issue(
            &format!("{path}/required"),
            "type",
            "expected array of nonempty strings",
        ));
    }
    if let Some(value) = object.get("additionalProperties")
        && !value.is_boolean()
    {
        check_node(value, &format!("{path}/additionalProperties"), depth + 1)?;
    }
    if let Some(value) = object.get("items") {
        check_node(value, &format!("{path}/items"), depth + 1)?;
    }
    if object
        .get("enum")
        .is_some_and(|value| value.as_array().is_none_or(Vec::is_empty))
    {
        return Err(issue(
            &format!("{path}/enum"),
            "type",
            "expected nonempty array",
        ));
    }
    for key in ["minLength", "maxLength", "minItems", "maxItems"] {
        if object
            .get(key)
            .is_some_and(|value| value.as_u64().is_none())
        {
            return Err(issue(
                &format!("{path}/{key}"),
                "type",
                "expected nonnegative integer",
            ));
        }
    }
    for key in ["minimum", "maximum"] {
        if object.get(key).is_some_and(|value| !value.is_number()) {
            return Err(issue(&format!("{path}/{key}"), "type", "expected number"));
        }
    }
    for (min, max) in [
        ("minLength", "maxLength"),
        ("minItems", "maxItems"),
        ("minimum", "maximum"),
    ] {
        if let (Some(a), Some(b)) = (
            object.get(min).and_then(Value::as_f64),
            object.get(max).and_then(Value::as_f64),
        ) && a > b
        {
            return Err(issue(
                &format!("{path}/{max}"),
                "invalidRange",
                "maximum must not be below minimum",
            ));
        }
    }
    if object
        .get("uniqueItems")
        .is_some_and(|value| !value.is_boolean())
    {
        return Err(issue(
            &format!("{path}/uniqueItems"),
            "type",
            "expected boolean",
        ));
    }
    for key in ["anyOf", "oneOf", "allOf"] {
        if let Some(value) = object.get(key) {
            let values = value
                .as_array()
                .filter(|values| !values.is_empty())
                .ok_or_else(|| {
                    issue(&format!("{path}/{key}"), "type", "expected nonempty array")
                })?;
            for (index, value) in values.iter().enumerate() {
                check_node(value, &format!("{path}/{key}/{index}"), depth + 1)?;
            }
        }
    }
    Ok(())
}

fn permits_object(value: &Value) -> bool {
    if let Some(kind) = value.get("type") {
        let allowed = kind.as_str() == Some("object")
            || kind
                .as_array()
                .is_some_and(|types| types.iter().any(|kind| kind.as_str() == Some("object")));
        if !allowed {
            return false;
        }
    }
    if value.get("const").is_some_and(|value| !value.is_object()) {
        return false;
    }
    if value.get("enum").is_some_and(|value| {
        value
            .as_array()
            .is_none_or(|values| !values.iter().any(Value::is_object))
    }) {
        return false;
    }
    if value
        .get("allOf")
        .and_then(Value::as_array)
        .is_some_and(|values| !values.iter().all(permits_object))
    {
        return false;
    }
    for key in ["anyOf", "oneOf"] {
        if value
            .get(key)
            .and_then(Value::as_array)
            .is_some_and(|values| !values.iter().any(permits_object))
        {
            return false;
        }
    }
    if value.get("additionalProperties").and_then(Value::as_bool) == Some(false)
        && let Some(required) = value.get("required").and_then(Value::as_array)
    {
        let properties = value.get("properties").and_then(Value::as_object);
        if required
            .iter()
            .filter_map(Value::as_str)
            .any(|name| !properties.is_some_and(|properties| properties.contains_key(name)))
        {
            return false;
        }
    }
    true
}

/// Check a schema's supported structure and whether it can admit an object.
pub fn validate_output_schema(schema: &Value) -> Result<(), ValidationIssue> {
    check_node(schema, "/jsonSchema", 0)?;
    if !permits_object(schema) {
        return Err(issue(
            "/jsonSchema",
            "invalidSchema",
            "output schema must allow an object",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn checks_supported_types_bounds_and_root() {
        assert!(validate_output_schema(&json!({"type":"object", "properties":{"name":{"type":"string","minLength":1}}, "required":["name"]})).is_ok());
        assert!(validate_output_schema(&json!({"not":{}})).is_err());
        assert!(validate_output_schema(&json!({"type":"string"})).is_err());
        assert!(
            validate_output_schema(
                &json!({"type":"object", "properties":{"x":{"minLength":3,"maxLength":2}}})
            )
            .is_err()
        );
        assert!(
            validate_output_schema(
                &json!({"type":"object", "additionalProperties":false, "required":["missing"]})
            )
            .is_err()
        );
    }
}
