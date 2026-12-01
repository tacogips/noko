use noko_session::outputschema::{ValidationStatus, ValidatorOptions, validate_output};
use serde_json::{Map, Value, json};

pub(super) fn project(value: &Value, schema: &Value, depth: usize) -> Option<Value> {
    if depth > 16 {
        return None;
    }
    let selected = match schema.get("type")?.as_str()? {
        "object" => {
            let object = value.as_object()?;
            let properties = schema.get("properties")?.as_object()?;
            let mut out = Map::new();
            for (k, s) in properties {
                if let Some(v) = object.get(k).and_then(|v| project(v, s, depth + 1)) {
                    out.insert(k.clone(), v);
                }
            }
            Value::Object(out)
        }
        "array" => {
            let items = value.as_array()?;
            if items.len() > 10_000 {
                return None;
            }
            let child = schema.get("items")?;
            Value::Array(
                items
                    .iter()
                    .map(|v| project(v, child, depth + 1))
                    .collect::<Option<Vec<_>>>()?,
            )
        }
        "string" | "integer" | "number" | "boolean" | "null" => value.clone(),
        _ => return None,
    };
    let wrapper = json!({"type":"object","properties":{"value":schema},"required":["value"],"additionalProperties":false});
    (validate_output(
        &wrapper,
        &json!({"value":selected}),
        true,
        &ValidatorOptions::default(),
    )
    .ok()?
        == ValidationStatus::Accepted)
        .then_some(selected)
}
