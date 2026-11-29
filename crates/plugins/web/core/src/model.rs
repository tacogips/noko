//! Shared response and conservative schema helpers.
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Command process exit codes.
pub const EXIT_SUCCESS: i32 = 0;
pub const EXIT_INVALID_INPUT: i32 = 2;
pub const EXIT_HTTP_STATUS: i32 = 5;

/// A fetched result with JSON values represented without floating-point conversion.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FetchOutput {
    pub url: String,
    pub status: u16,
    pub data: Value,
}

/// Canonicalize HTTP URLs without discarding query data.
pub fn normalize_source_url(raw: &str) -> Result<String, url::ParseError> {
    let mut url = url::Url::parse(raw)?;
    url.set_fragment(None);
    Ok(url.into())
}

/// Validate a conservative JSON Schema subset; unsupported constraints fail closed.
pub fn validate_schema(schema: &Value, value: &Value) -> Result<(), &'static str> {
    validate(schema, value, 0)
}

fn validate(schema: &Value, value: &Value, depth: usize) -> Result<(), &'static str> {
    if depth > 64 {
        return Err("schema depth exceeded");
    }
    let map = schema.as_object().ok_or("schema must be an object")?;
    for key in map.keys() {
        if !matches!(
            key.as_str(),
            "type"
                | "properties"
                | "required"
                | "items"
                | "enum"
                | "additionalProperties"
                | "description"
                | "title"
        ) {
            return Err("unsupported schema keyword");
        }
    }
    if let Some(kind) = map.get("type") {
        let matches = match kind.as_str().ok_or("invalid schema type")? {
            "object" => value.is_object(),
            "array" => value.is_array(),
            "string" => value.is_string(),
            "number" => value.is_number(),
            "integer" => value.as_i64().is_some() || value.as_u64().is_some(),
            "boolean" => value.is_boolean(),
            "null" => value.is_null(),
            _ => return Err("unsupported schema type"),
        };
        if !matches {
            return Err("type mismatch");
        }
    }
    if let Some(choices) = map.get("enum")
        && !choices.as_array().ok_or("invalid enum")?.contains(value)
    {
        return Err("enum mismatch");
    }
    if let Some(extra) = map.get("additionalProperties")
        && !extra.is_boolean()
        && !extra.is_object()
    {
        return Err("invalid additionalProperties");
    }
    if let Some(object) = value.as_object() {
        if let Some(required) = map.get("required") {
            for key in required.as_array().ok_or("invalid required")? {
                if !object.contains_key(key.as_str().ok_or("invalid required key")?) {
                    return Err("missing property");
                }
            }
        }
        let props = map
            .get("properties")
            .map(|v| v.as_object().ok_or("invalid properties"))
            .transpose()?;
        for (key, item) in object {
            if let Some(child) = props.and_then(|p| p.get(key)) {
                validate(child, item, depth + 1)?;
            } else if let Some(extra) = map.get("additionalProperties") {
                match extra {
                    Value::Bool(false) => return Err("additional property"),
                    Value::Bool(true) => {}
                    Value::Object(_) => validate(extra, item, depth + 1)?,
                    _ => return Err("invalid additionalProperties"),
                }
            }
        }
    }
    if let (Some(items), Some(array)) = (map.get("items"), value.as_array()) {
        for item in array {
            validate(items, item, depth + 1)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserves_numbers_and_rejects_invalid_schema_values() {
        let value: Value = serde_json::from_str("{\"n\":9007199254740993}").unwrap();
        assert_eq!(value["n"].as_u64(), Some(9_007_199_254_740_993));
        let schema = serde_json::json!({"type":"object", "required":["n"], "properties":{"n":{"type":"integer"}}, "additionalProperties":false});
        assert!(validate_schema(&schema, &value).is_ok());
        assert!(validate_schema(&schema, &serde_json::json!({"n":"1"})).is_err());
        assert!(validate_schema(&serde_json::json!({"pattern":"x"}), &value).is_err());
    }
    #[test]
    fn normalization_is_idempotent() {
        let once = normalize_source_url("HTTPS://Example.COM:443/a#fragment").unwrap();
        assert_eq!(normalize_source_url(&once).unwrap(), once);
    }
    #[test]
    fn additional_property_schema_is_enforced() {
        let schema =
            serde_json::json!({"type":"object", "additionalProperties":{"type":"integer"}});
        assert!(validate_schema(&schema, &serde_json::json!({"n":1})).is_ok());
        assert!(validate_schema(&schema, &serde_json::json!({"n":"wrong"})).is_err());
        assert!(
            validate_schema(
                &serde_json::json!({"additionalProperties":null}),
                &serde_json::json!({})
            )
            .is_err()
        );
    }
}
