//! Article draft and publish request validation and projection.

use crate::mutations::MutationRequest;
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// A validated article mutation.
#[derive(Debug)]
pub struct ArticleOperation {
    request: MutationRequest,
    draft: bool,
}

/// Whether the field is an article operation.
pub fn supports(field: &str) -> bool {
    matches!(field, "createArticleDraft" | "publishArticle")
}

/// Whether a result field belongs to the selected article operation.
pub fn selection_allowed(field: &str, selection: &str) -> bool {
    match field {
        "createArticleDraft" => matches!(selection, "id" | "title"),
        "publishArticle" => selection == "postId",
        _ => false,
    }
}

fn string_arg(args: &mut BTreeMap<String, Value>, key: &str) -> Result<String, XErrorCode> {
    args.remove(key)
        .and_then(|value| value.as_str().map(str::to_owned))
        .ok_or(XErrorCode::ValidationError)
}

fn content_state(raw: &str) -> Result<Value, XErrorCode> {
    let mut state: Value = serde_json::from_str(raw).map_err(|_| XErrorCode::ValidationError)?;
    let object = state.as_object_mut().ok_or(XErrorCode::ValidationError)?;
    let blocks = object
        .get("blocks")
        .and_then(Value::as_array)
        .ok_or(XErrorCode::ValidationError)?;
    if blocks.is_empty()
        || !blocks.iter().all(|block| {
            ["key", "text", "type"]
                .iter()
                .all(|key| block.get(key).is_some_and(Value::is_string))
                && ["inline_style_ranges", "entity_ranges"].iter().all(|key| {
                    block
                        .get(key)
                        .and_then(Value::as_array)
                        .is_some_and(|values| values.iter().all(Value::is_object))
                })
                && block.get("data").is_some_and(Value::is_object)
        })
    {
        return Err(XErrorCode::ValidationError);
    }
    match object.get("entities") {
        Some(Value::Array(entities)) if entities.iter().all(Value::is_object) => {}
        None => {
            object.insert("entities".into(), json!([]));
        }
        _ => return Err(XErrorCode::ValidationError),
    }
    Ok(state)
}

fn escape_id(id: &str) -> Result<String, XErrorCode> {
    if id.trim().is_empty() || matches!(id, "." | "..") {
        return Err(XErrorCode::ValidationError);
    }
    let mut encoded = String::new();
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    for byte in id.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(char::from(byte));
        } else {
            encoded.push('%');
            encoded.push(char::from(HEX[usize::from(byte >> 4)]));
            encoded.push(char::from(HEX[usize::from(byte & 15)]));
        }
    }
    Ok(encoded)
}

impl ArticleOperation {
    /// Validate the mutation and construct its single provider request.
    pub fn new(field: &str, mut args: BTreeMap<String, Value>) -> Result<Self, XErrorCode> {
        let (path, body, draft) = match field {
            "createArticleDraft" => {
                let title = string_arg(&mut args, "title")?;
                let text = args.remove("text");
                let rich = args.remove("contentStateJSON");
                let state = if let Some(rich) = rich {
                    content_state(rich.as_str().ok_or(XErrorCode::ValidationError)?)?
                } else {
                    let text = text
                        .and_then(|v| v.as_str().map(str::to_owned))
                        .ok_or(XErrorCode::ValidationError)?;
                    json!({"blocks":[{"key":"xgw0","text":text,"type":"unstyled","inline_style_ranges":[],"entity_ranges":[],"data":{}}],"entities":[]})
                };
                (
                    "/2/articles/draft".to_owned(),
                    json!({"title":title,"content_state":state}),
                    true,
                )
            }
            "publishArticle" => {
                let id = escape_id(&string_arg(&mut args, "articleId")?)?;
                (format!("/2/articles/{id}/publish"), json!({}), false)
            }
            _ => return Err(XErrorCode::ValidationError),
        };
        if !args.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        Ok(Self {
            request: MutationRequest {
                method: "POST",
                path,
                body: Some(body),
            },
            draft,
        })
    }

    /// Return the validated provider request.
    pub fn request(&self) -> MutationRequest {
        self.request.clone()
    }

    /// Project provider data to the GraphQL result.
    pub fn project(&self, response: &Value) -> Value {
        let string = |key: &str| match response.get("data").and_then(|data| data.get(key)) {
            Some(Value::String(value)) => value.clone(),
            Some(Value::Null) | None => String::new(),
            Some(value) => value.to_string(),
        };
        if self.draft {
            json!({"id": string("id"), "title": string("title")})
        } else {
            json!({"postId": string("post_id")})
        }
    }
}
