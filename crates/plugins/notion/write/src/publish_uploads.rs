//! Local attachment preparation for page publishing.
use crate::{
    async_upload::upload_local_file_async,
    confined_roots::ConfinedRoots,
    publish::{PublishError, publish_page},
    uploads::UploadOptions,
};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};
use tokio_util::sync::CancellationToken;

fn collect_paths(value: &Value, paths: &mut BTreeSet<String>) {
    match value {
        Value::Object(map) => {
            if let Some(path) = map
                .get("local_file")
                .and_then(|v| v.get("path"))
                .and_then(Value::as_str)
            {
                paths.insert(path.to_owned());
            }
            for child in map.values() {
                collect_paths(child, paths);
            }
        }
        Value::Array(values) => {
            for child in values {
                collect_paths(child, paths);
            }
        }
        _ => {}
    }
}

fn replace(value: &mut Value, results: &BTreeMap<String, Result<String, String>>) {
    match value {
        Value::Object(map) => {
            let kind = map
                .get("type")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .or_else(|| {
                    if map.len() == 1 {
                        map.keys().next().cloned()
                    } else {
                        None
                    }
                });
            if let Some(kind) = kind
                && let Some(body) = map.get_mut(&kind)
                && let Some(path) = body
                    .get("local_file")
                    .and_then(|v| v.get("path"))
                    .and_then(Value::as_str)
                && let Some(result) = results.get(path)
            {
                match result {
                    Ok(id) => {
                        if let Some(body) = body.as_object_mut() {
                            body.remove("local_file");
                            body.insert("type".into(), "file_upload".into());
                            body.insert("file_upload".into(), json!({"id":id}));
                        }
                    }
                    Err(message) => {
                        *value = json!({"type":"paragraph","paragraph":{"rich_text":[{"type":"text","text":{"content":message}}]}});
                        return;
                    }
                }
            }
            if let Some(map) = value.as_object_mut() {
                for child in map.values_mut() {
                    replace(child, results);
                }
            }
        }
        Value::Array(values) => {
            for child in values {
                replace(child, results);
            }
        }
        _ => {}
    }
}

async fn upload_one(
    path: &str,
    roots: &ConfinedRoots,
    token: &str,
    cancel: &CancellationToken,
) -> Result<String, String> {
    upload_local_file_async(
        roots,
        Path::new(path),
        UploadOptions {
            filename: None,
            content_type: None,
            kind: None,
        },
        token,
        cancel,
    )
    .await
    .map(|file| file.file_upload_id)
    .map_err(|_| "local file upload failed".into())
}

/// Normalize local attachments, then publish the resulting blocks.
pub async fn publish_page_with_attachments(
    arguments: &Map<String, Value>,
    roots: &ConfinedRoots,
    allow: bool,
    token: &str,
    cancel: &CancellationToken,
) -> Result<Value, PublishError> {
    let mut args = arguments.clone();
    let children = args
        .get_mut("children")
        .ok_or(PublishError::Policy("children must be an array"))?;
    let mut paths = BTreeSet::new();
    collect_paths(children, &mut paths);
    let paths: Vec<_> = paths.into_iter().collect();
    let mut results = BTreeMap::new();
    for group in paths.chunks(3) {
        if !allow {
            for path in group {
                results.insert(
                    path.clone(),
                    Err("local file attachments are disabled".into()),
                );
            }
            continue;
        }
        let first = upload_one(&group[0], roots, token, cancel);
        let second = async {
            match group.get(1) {
                Some(path) => Some(upload_one(path, roots, token, cancel).await),
                None => None,
            }
        };
        let third = async {
            match group.get(2) {
                Some(path) => Some(upload_one(path, roots, token, cancel).await),
                None => None,
            }
        };
        let (a, b, c) = tokio::join!(first, second, third);
        results.insert(group[0].clone(), a);
        if let (Some(path), Some(result)) = (group.get(1), b) {
            results.insert(path.clone(), result);
        }
        if let (Some(path), Some(result)) = (group.get(2), c) {
            results.insert(path.clone(), result);
        }
    }
    replace(children, &results);
    let uploaded: Vec<_> = results
        .iter()
        .filter_map(|(path, r)| r.as_ref().ok().map(|id| json!({"path":path,"id":id})))
        .collect();
    let failed: Vec<_> = results
        .iter()
        .filter_map(|(path, r)| {
            r.as_ref()
                .err()
                .map(|message| json!({"path":path,"error":message}))
        })
        .collect();
    match publish_page(&args, token, cancel).await {
        Ok(mut value) => {
            value["uploadedFiles"] = json!(uploaded);
            value["failedUploads"] = json!(failed);
            Ok(value)
        }
        Err(PublishError::Incomplete(mut failure)) => {
            if let Some(raw) = failure.message.strip_prefix("publishPage incomplete: ")
                && let Ok(mut value) = serde_json::from_str::<Value>(raw)
                && value.is_object()
            {
                value["uploadedFiles"] = json!(uploaded);
                value["failedUploads"] = json!(failed);
                failure.message = format!("publishPage incomplete: {value}");
            }
            Err(PublishError::Incomplete(failure))
        }
        Err(error) => Err(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fallback_replaces_untyped_local_attachment() {
        let mut value = json!({"file":{"local_file":{"path":"a"}}});
        let results = BTreeMap::from([(
            "a".into(),
            Err("local file attachments are disabled".into()),
        )]);
        replace(&mut value, &results);
        assert_eq!(value["type"], "paragraph");
        assert_eq!(
            value["paragraph"]["rich_text"][0]["text"]["content"],
            "local file attachments are disabled"
        );
    }
}
