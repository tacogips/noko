//! Result budget checks and field projection.

use super::{LIMIT_CONTAINER_ENTRIES, LIMIT_DEPTH, LIMIT_RESOLVER_RESULT_NODES, ast::Field};
use serde_json::{Map, Value};

/// Verify the entire result before projecting selected fields.
pub fn check_result(value: &Value) -> Result<(), &'static str> {
    let mut pending = vec![(value, 1_usize)];
    let mut nodes = 0_usize;
    while let Some((value, depth)) = pending.pop() {
        nodes += 1;
        if nodes > LIMIT_RESOLVER_RESULT_NODES || depth > LIMIT_DEPTH {
            return Err("resolver result exceeds resource limit");
        }
        match value {
            Value::Array(items) => {
                if items.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err("resolver result exceeds resource limit");
                }
                pending.extend(items.iter().map(|item| (item, depth + 1)));
            }
            Value::Object(fields) => {
                if fields.len() > LIMIT_CONTAINER_ENTRIES {
                    return Err("resolver result exceeds resource limit");
                }
                pending.extend(fields.values().map(|item| (item, depth + 1)));
            }
            Value::Number(number) if number.as_f64().is_some_and(|n| !n.is_finite()) => {
                return Err("resolver result contains a non-finite number");
            }
            _ => {}
        }
    }
    Ok(())
}

/// Project selected fields recursively, rejecting incompatible resolver shapes.
pub fn project(value: &Value, fields: &[Field]) -> Result<Value, &'static str> {
    if fields.is_empty() || value.is_null() {
        return Ok(value.clone());
    }
    match value {
        Value::Array(items) => items
            .iter()
            .map(|item| project(item, fields))
            .collect::<Result<Vec<_>, _>>()
            .map(Value::Array),
        Value::Object(object) => {
            let mut output = Map::new();
            for field in fields {
                let child = object
                    .get(&field.name)
                    .ok_or("resolver result is missing a selected field")?;
                output.insert(
                    field.response_key().to_owned(),
                    project(child, &field.selection)?,
                );
            }
            Ok(Value::Object(output))
        }
        _ => Err("resolver result does not match its selection"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn hidden_result_nodes_are_checked() {
        let value = json!({"selected": 1, "hidden": vec![0; LIMIT_CONTAINER_ENTRIES + 1]});
        assert!(check_result(&value).is_err());
    }

    #[test]
    fn projection_handles_aliases_and_lists() {
        let selection = vec![Field {
            name: "name".into(),
            alias: Some("label".into()),
            arguments: vec![],
            selection: vec![],
        }];
        assert_eq!(
            project(&json!([{"name":"a","hidden":1}]), &selection),
            Ok(json!([{"label":"a"}]))
        );
    }
}
