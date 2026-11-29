//! Strict bounded mutation input validation.
use serde_json::Value;

/// Supported structured mutation payloads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Schema {
    ProductTags,
    QuickReplies,
    ButtonTemplate,
    IceBreakers,
    PersistentMenu,
}

fn object<'a>(
    value: &'a Value,
    allowed: &[&str],
    required: &[&str],
) -> Result<&'a serde_json::Map<String, Value>, &'static str> {
    let obj = value.as_object().ok_or("INPUT_INVALID")?;
    if obj.keys().any(|key| !allowed.contains(&key.as_str()))
        || required.iter().any(|key| !obj.contains_key(*key))
    {
        return Err("INPUT_INVALID");
    }
    Ok(obj)
}
fn string(obj: &serde_json::Map<String, Value>, key: &str) -> Result<(), &'static str> {
    if obj
        .get(key)
        .and_then(Value::as_str)
        .is_some_and(|s| !s.trim().is_empty())
    {
        Ok(())
    } else {
        Err("INPUT_INVALID")
    }
}
fn list<'a>(
    obj: &'a serde_json::Map<String, Value>,
    key: &str,
    max: usize,
) -> Result<&'a Vec<Value>, &'static str> {
    let list = obj
        .get(key)
        .and_then(Value::as_array)
        .ok_or("INPUT_INVALID")?;
    if !(1..=max).contains(&list.len()) {
        return Err("INPUT_INVALID");
    }
    Ok(list)
}

/// Parse a size-capped JSON document and reject unknown keys or invalid counts.
pub fn validate(schema: Schema, bytes: &[u8]) -> Result<Value, &'static str> {
    let value = crate::parse_json(bytes).map_err(|_| "INPUT_INVALID")?;
    let (list_key, max, outer, outer_required, item_allowed, item_required) = match schema {
        Schema::ProductTags => (
            "tags",
            5,
            &["tags"][..],
            &["tags"][..],
            &["product_id", "x", "y"][..],
            &["product_id"][..],
        ),
        Schema::QuickReplies => (
            "replies",
            13,
            &["text", "replies"][..],
            &["text", "replies"][..],
            &["content_type", "title", "payload"][..],
            &["content_type"][..],
        ),
        Schema::ButtonTemplate => (
            "buttons",
            3,
            &["kind", "text", "buttons"][..],
            &["kind", "text", "buttons"][..],
            &["type", "title", "payload", "url"][..],
            &["type", "title"][..],
        ),
        Schema::IceBreakers => (
            "ice_breakers",
            4,
            &["ice_breakers"][..],
            &["ice_breakers"][..],
            &["question", "payload"][..],
            &["question", "payload"][..],
        ),
        Schema::PersistentMenu => (
            "items",
            3,
            &["items"][..],
            &["items"][..],
            &["title", "type", "payload", "url"][..],
            &["title", "type"][..],
        ),
    };
    let obj = object(&value, outer, outer_required)?;
    if matches!(schema, Schema::QuickReplies | Schema::ButtonTemplate) {
        string(obj, "text")?;
    }
    if schema == Schema::ButtonTemplate && obj.get("kind").and_then(Value::as_str) != Some("button")
    {
        return Err("INPUT_INVALID");
    }
    for item in list(obj, list_key, max)? {
        let item = object(item, item_allowed, item_required)?;
        for key in item_required {
            string(item, key)?;
        }
        match schema {
            Schema::ProductTags => match (item.get("x"), item.get("y")) {
                (None, None) => {}
                (Some(x), Some(y))
                    if [x, y].iter().all(|v| {
                        v.as_f64()
                            .is_some_and(|n| n.is_finite() && (0.0..=1.0).contains(&n))
                    }) => {}
                _ => return Err("INPUT_INVALID"),
            },
            Schema::QuickReplies => match item.get("content_type").and_then(Value::as_str) {
                Some("text") => {
                    string(item, "title")?;
                    string(item, "payload")?;
                    if item["title"]
                        .as_str()
                        .is_none_or(|s| s.chars().count() > 20)
                    {
                        return Err("INPUT_INVALID");
                    }
                }
                Some("user_phone_number" | "user_email")
                    if !item.contains_key("title") && !item.contains_key("payload") => {}
                _ => return Err("INPUT_INVALID"),
            },
            Schema::ButtonTemplate | Schema::PersistentMenu => {
                if item["title"]
                    .as_str()
                    .is_none_or(|s| s.chars().count() > 20)
                {
                    return Err("INPUT_INVALID");
                }
                match item.get("type").and_then(Value::as_str) {
                    Some("postback") if !item.contains_key("url") => string(item, "payload")?,
                    Some("web_url") if !item.contains_key("payload") => {
                        let raw = item
                            .get("url")
                            .and_then(Value::as_str)
                            .ok_or("INPUT_INVALID")?;
                        let url = url::Url::parse(raw).map_err(|_| "INPUT_INVALID")?;
                        if url.scheme() != "https"
                            || url.host_str().is_none()
                            || !url.username().is_empty()
                            || url.password().is_some()
                        {
                            return Err("INPUT_INVALID");
                        }
                    }
                    _ => return Err("INPUT_INVALID"),
                }
            }
            Schema::IceBreakers => {}
        }
        for (key, val) in item {
            if matches!(key.as_str(), "x" | "y") {
                if !val.is_number() {
                    return Err("INPUT_INVALID");
                }
            } else if !val.is_string() {
                return Err("INPUT_INVALID");
            }
        }
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn all_schema_limits_and_unknown_fields_are_rejected() {
        let examples = [
            (
                Schema::ProductTags,
                "tags",
                5,
                serde_json::json!({"product_id":"1"}),
            ),
            (
                Schema::QuickReplies,
                "replies",
                13,
                serde_json::json!({"content_type":"text","title":"Yes","payload":"yes"}),
            ),
            (
                Schema::ButtonTemplate,
                "buttons",
                3,
                serde_json::json!({"type":"postback","title":"a","payload":"p"}),
            ),
            (
                Schema::IceBreakers,
                "ice_breakers",
                4,
                serde_json::json!({"question":"a","payload":"b"}),
            ),
            (
                Schema::PersistentMenu,
                "items",
                3,
                serde_json::json!({"type":"postback","title":"a","payload":"p"}),
            ),
        ];
        for (schema, key, max, item) in examples {
            let mut value = serde_json::json!({});
            if matches!(schema, Schema::QuickReplies | Schema::ButtonTemplate) {
                value["text"] = "hi".into();
            }
            if schema == Schema::ButtonTemplate {
                value["kind"] = "button".into();
            }
            value[key] = vec![item.clone(); max].into();
            assert!(validate(schema, value.to_string().as_bytes()).is_ok());
            value[key] = vec![item.clone(); max + 1].into();
            assert!(validate(schema, value.to_string().as_bytes()).is_err());
            value[key] = Vec::<Value>::new().into();
            assert!(validate(schema, value.to_string().as_bytes()).is_err());
            value[key] = vec![item].into();
            value[key][0]["unknown"] = true.into();
            assert!(validate(schema, value.to_string().as_bytes()).is_err());
        }
        for bad in [
            serde_json::json!({"text":"Hi","replies":[{"content_type":"text"}]}),
            serde_json::json!({"text":"Hi","replies":[{"content_type":"user_email","payload":"unexpected"}]}),
            serde_json::json!({"text":"Hi","replies":[{"content_type":"unknown"}]}),
        ] {
            assert!(validate(Schema::QuickReplies, bad.to_string().as_bytes()).is_err());
        }
        for bad in [
            serde_json::json!({"items":[{"type":"postback","title":"a"}]}),
            serde_json::json!({"items":[{"type":"web_url","title":"a","url":"http://example.com"}]}),
            serde_json::json!({"items":[{"type":"web_url","title":"a","url":"https://user@example.com"}]}),
        ] {
            assert!(validate(Schema::PersistentMenu, bad.to_string().as_bytes()).is_err());
        }
        for bad in [
            serde_json::json!({"tags":[{"product_id":"1","x":0.5}]}),
            serde_json::json!({"tags":[{"product_id":"1","x":2,"y":0}]}),
        ] {
            assert!(validate(Schema::ProductTags, bad.to_string().as_bytes()).is_err());
        }
        assert!(validate(Schema::IceBreakers, &vec![b' '; crate::MAX_JSON_SIZE + 1]).is_err());
    }
}
