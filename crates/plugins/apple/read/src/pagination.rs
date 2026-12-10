use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use serde_json::{Map, Value, json};

pub(crate) fn paginate(
    value: Value,
    args: &Map<String, Value>,
    max_items: u32,
    scope: &str,
) -> Result<Value, AppleError> {
    let invalid = || AppleError::coded(ErrorCode::InvalidArgument, "Invalid page argument");
    let limit = match args.get("first") {
        None | Some(Value::Null) => max_items as usize,
        Some(value) => usize::try_from(value.as_u64().ok_or_else(invalid)?)
            .map_err(|_| invalid())?
            .min(max_items as usize),
    };
    if limit == 0 {
        return Err(invalid());
    }
    let start = match args.get("after") {
        None | Some(Value::Null) => 0,
        Some(Value::String(cursor)) => {
            let bytes = URL_SAFE_NO_PAD.decode(cursor).map_err(|_| invalid())?;
            let decoded = std::str::from_utf8(&bytes).map_err(|_| invalid())?;
            let (cursor_scope, offset) = decoded.rsplit_once(':').ok_or_else(invalid)?;
            if cursor_scope != scope {
                return Err(invalid());
            }
            offset.parse::<usize>().map_err(|_| invalid())?
        }
        _ => return Err(invalid()),
    };
    let items = value
        .as_array()
        .ok_or_else(|| AppleError::coded(ErrorCode::NativeFailure, "Invalid list response"))?;
    if start > items.len() {
        return Err(invalid());
    }
    let end = start.saturating_add(limit).min(items.len());
    let next_cursor = (end < items.len()).then(|| URL_SAFE_NO_PAD.encode(format!("{scope}:{end}")));
    Ok(json!({"items": &items[start..end], "next_cursor": next_cursor}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pages_respect_cap_and_validate_cursors() {
        let values = json!([1, 2, 3, 4]);
        let first = paginate(
            values.clone(),
            &json!({"first": 9}).as_object().unwrap().clone(),
            2,
            "notes:f",
        )
        .unwrap();
        assert_eq!(first["items"], json!([1, 2]));
        let cursor = first["next_cursor"].as_str().unwrap();
        let args = json!({"first": 2, "after": cursor})
            .as_object()
            .unwrap()
            .clone();
        let second = paginate(values.clone(), &args, 2, "notes:f").unwrap();
        assert_eq!(second, json!({"items": [3, 4], "next_cursor": null}));
        assert!(paginate(values.clone(), &args, 2, "notes:other").is_err());
        assert!(
            paginate(
                values.clone(),
                &json!({"first": 0}).as_object().unwrap().clone(),
                2,
                "notes:f"
            )
            .is_err()
        );
        assert!(
            paginate(
                values,
                &json!({"after": "invalid"}).as_object().unwrap().clone(),
                2,
                "notes:f"
            )
            .is_err()
        );
    }
}
