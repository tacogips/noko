//! Filtered stream rule updates and response projection.
use crate::mutations::MutationRequest;
use serde_json::{Value, json};
use std::{collections::BTreeMap, io};

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, "invalid stream rules")
}

pub struct StreamRules {
    body: Value,
    query: String,
}
impl StreamRules {
    pub fn new(mut args: BTreeMap<String, Value>) -> io::Result<Self> {
        let mut body = serde_json::Map::new();
        for (key, target) in [("addJSON", "add"), ("deleteJSON", "delete")] {
            if let Some(value) = args.remove(key) {
                let raw = value.as_str().ok_or_else(invalid)?;
                let parsed: Value = serde_json::from_str(raw).map_err(|_| invalid())?;
                if !parsed.is_object() && !parsed.is_array() {
                    return Err(invalid());
                }
                body.insert(target.into(), parsed);
            }
        }
        if body.is_empty() {
            return Err(invalid());
        }
        let mut query = Vec::new();
        for (key, target) in [("dryRun", "dry_run"), ("deleteAll", "delete_all")] {
            if let Some(value) = args.remove(key) {
                query.push(format!(
                    "{}={}",
                    target,
                    value.as_bool().ok_or_else(invalid)?
                ));
            }
        }
        if !args.is_empty() {
            return Err(invalid());
        }
        Ok(Self {
            body: Value::Object(body),
            query: query.join("&"),
        })
    }
    pub fn request(&self) -> MutationRequest {
        let mut path = "/2/tweets/search/stream/rules".to_owned();
        if !self.query.is_empty() {
            path.push('?');
            path.push_str(&self.query);
        }
        MutationRequest {
            method: "POST",
            path,
            body: Some(self.body.clone()),
        }
    }
    pub fn project(&self, response: &Value, selection: &BTreeMap<String, Vec<String>>) -> Value {
        let rows = response
            .get("data")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let meta = response.get("meta").cloned().unwrap_or_else(|| json!({}));
        let mut full = serde_json::Map::new();
        full.insert("rules".into(), Value::Array(rows.iter().map(|row| json!({"id": row.get("id").and_then(Value::as_str).unwrap_or(""), "value": row.get("value").and_then(Value::as_str).unwrap_or(""), "tag": row.get("tag").filter(|v| v.is_string())})).collect()));
        let mut page = serde_json::Map::new();
        page.insert(
            "resultCount".into(),
            meta.get("result_count")
                .and_then(Value::as_i64)
                .map_or_else(|| json!(rows.len()), |n| json!(n)),
        );
        for (src, dst) in [
            ("next_token", "nextToken"),
            ("previous_token", "previousToken"),
            ("newest_id", "newestId"),
            ("oldest_id", "oldestId"),
        ] {
            page.insert(
                dst.into(),
                meta.get(src)
                    .filter(|v| v.is_string())
                    .cloned()
                    .unwrap_or(Value::Null),
            );
        }
        full.insert("pageInfo".into(), Value::Object(page));
        full.insert(
            "sent".into(),
            meta.get("sent")
                .filter(|v| v.is_string())
                .cloned()
                .unwrap_or(Value::Null),
        );
        let summary = meta
            .get("summary")
            .filter(|v| v.is_object())
            .map(|s| {
                let mut out = serde_json::Map::new();
                for (src, dst) in [
                    ("created", "created"),
                    ("deleted", "deleted"),
                    ("invalid", "invalid"),
                    ("not_created", "notCreated"),
                    ("not_deleted", "notDeleted"),
                    ("valid", "valid"),
                ] {
                    if let Some(value) = s.get(src) {
                        let count = value
                            .as_i64()
                            .or_else(|| value.as_f64().map(|number| number as i64))
                            .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
                            .unwrap_or(0);
                        out.insert(dst.into(), json!(count));
                    }
                }
                if out.is_empty() {
                    Value::Null
                } else {
                    Value::Object(out)
                }
            })
            .unwrap_or(Value::Null);
        full.insert("summary".into(), summary);
        let errors = response
            .get("errors")
            .and_then(Value::as_array)
            .filter(|e| !e.is_empty())
            .map(|errors| {
                Value::Array(
                    errors
                        .iter()
                        .map(|error| {
                            let mut out = serde_json::Map::new();
                            for key in ["title", "type", "detail", "status"] {
                                let v = error
                                    .get(key)
                                    .filter(|v| {
                                        if key == "status" {
                                            v.is_i64() || v.is_u64()
                                        } else {
                                            v.is_string()
                                        }
                                    })
                                    .cloned()
                                    .unwrap_or(Value::Null);
                                out.insert(key.into(), v);
                            }
                            Value::Object(out)
                        })
                        .collect(),
                )
            })
            .unwrap_or(Value::Null);
        full.insert("errors".into(), errors);
        let mut out = serde_json::Map::new();
        for (key, fields) in selection {
            let v = full.get(key).cloned().unwrap_or(Value::Null);
            let project = |v: &Value| {
                let mut o = serde_json::Map::new();
                for field in fields {
                    o.insert(field.clone(), v.get(field).cloned().unwrap_or(Value::Null));
                }
                Value::Object(o)
            };
            let v = if v.is_null() || fields.is_empty() {
                v
            } else if let Some(rows) = v.as_array() {
                Value::Array(rows.iter().map(project).collect())
            } else {
                project(&v)
            };
            out.insert(key.clone(), v);
        }
        Value::Object(out)
    }
}
