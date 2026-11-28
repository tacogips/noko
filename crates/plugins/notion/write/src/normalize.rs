//! Normalize rich text and block shape before publishing.
use crate::chunking::split_rich_text;
use serde_json::{Value, json};

/// Normalize blocks recursively, preserving nested children only on the first overflow sibling.
pub fn normalize_blocks(blocks: Vec<Value>) -> Result<Vec<Value>, &'static str> {
    let mut output = Vec::new();
    for mut block in blocks {
        let object = block.as_object_mut().ok_or("block must be an object")?;
        let kind = if let Some(kind) = object.get("type").and_then(Value::as_str) {
            kind.to_owned()
        } else if object.len() == 1 {
            let kind = object
                .keys()
                .next()
                .ok_or("block type is required")?
                .clone();
            object.insert("type".into(), json!(kind));
            kind
        } else {
            return Err("block type is required");
        };
        let body = object
            .get_mut(&kind)
            .and_then(Value::as_object_mut)
            .ok_or("block body is required")?;
        if let Some(children) = body.get_mut("children") {
            let nested = children.as_array_mut().ok_or("children must be an array")?;
            *nested = normalize_blocks(std::mem::take(nested))?;
        }
        let Some(rich) = body.get_mut("rich_text") else {
            output.push(block);
            continue;
        };
        let nodes = rich.as_array_mut().ok_or("rich_text must be an array")?;
        let mut normalized = Vec::new();
        for node in std::mem::take(nodes) {
            if let Some(text) = node.pointer("/text/content").and_then(Value::as_str) {
                for part in split_rich_text(text) {
                    let mut copy = node.clone();
                    if let Some(content) = copy.pointer_mut("/text/content") {
                        *content = json!(part);
                    }
                    normalized.push(copy);
                }
            } else {
                normalized.push(node);
            }
        }
        let overflow: Vec<Vec<Value>> = normalized.chunks(100).map(<[Value]>::to_vec).collect();
        if overflow.is_empty() {
            *nodes = Vec::new();
            output.push(block);
            continue;
        }
        *nodes = overflow[0].clone();
        output.push(block.clone());
        for more in overflow.into_iter().skip(1) {
            let mut sibling = block.clone();
            let body = sibling
                .get_mut(&kind)
                .and_then(Value::as_object_mut)
                .ok_or("block body is required")?;
            body.remove("children");
            body.insert("rich_text".into(), Value::Array(more));
            output.push(sibling);
        }
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn splits_utf16_and_overflow_without_duplicating_children() {
        let text = "x".repeat(200_001);
        let block = json!({"paragraph":{"rich_text":[{"type":"text","text":{"content":text}}],"children":[{"paragraph":{"rich_text":[]}}]}});
        let result = normalize_blocks(vec![block]).unwrap();
        assert_eq!(result.len(), 2);
        assert_eq!(result[0]["type"], "paragraph");
        assert_eq!(
            result[0]["paragraph"]["rich_text"]
                .as_array()
                .unwrap()
                .len(),
            100
        );
        assert!(result[0]["paragraph"].get("children").is_some());
        assert!(result[1]["paragraph"].get("children").is_none());
        assert_eq!(
            result[1]["paragraph"]["rich_text"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
    }
}
