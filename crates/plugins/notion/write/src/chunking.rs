//! Bounded preparation of Notion block requests.

use std::collections::VecDeque;

use serde_json::Value;

/// Maximum number of top-level blocks in an append request.
pub const MAX_TOP_LEVEL_BLOCKS: usize = 100;
/// Maximum number of nested blocks in an append request.
pub const MAX_NESTED_BLOCKS: usize = 900;
/// Maximum compact JSON size in bytes.
pub const MAX_BLOCK_BYTES: usize = 399_488;
/// Maximum length of a rich text element in UTF-16 code units.
pub const MAX_RICH_TEXT_UNITS: usize = 2_000;

/// Splits text without splitting Unicode scalar values or exceeding the UTF-16 limit.
#[must_use]
pub fn split_rich_text(text: &str) -> Vec<&str> {
    if text.is_empty() {
        return vec![text];
    }
    let mut result = Vec::new();
    let mut start = 0;
    let mut units = 0;
    for (index, character) in text.char_indices() {
        let width = character.len_utf16();
        if units + width > MAX_RICH_TEXT_UNITS {
            result.push(&text[start..index]);
            start = index;
            units = 0;
        }
        units += width;
    }
    result.push(&text[start..]);
    result
}

fn children(block: &Value) -> Option<&Vec<Value>> {
    let kind = block.get("type")?.as_str()?;
    block.get(kind)?.get("children")?.as_array()
}

fn nested_count(block: &Value) -> usize {
    children(block).map_or(0, |items| {
        items.iter().map(|item| 1 + nested_count(item)).sum()
    })
}

/// Splits blocks into requests satisfying all three simultaneous limits.
///
/// Returns an error if a single block cannot fit, so callers cannot accidentally
/// send an oversized request. Size includes the enclosing JSON array.
pub fn notion_block_chunks(blocks: Vec<Value>) -> Result<Vec<Vec<Value>>, &'static str> {
    let mut chunks = Vec::new();
    let mut current = Vec::new();
    let mut count = 0;
    let mut bytes = 2; // '[' and ']'
    for block in blocks {
        let nested = nested_count(&block);
        let size = serde_json::to_vec(&block)
            .map_err(|_| "cannot serialize block")?
            .len();
        if nested > MAX_NESTED_BLOCKS || size + 2 > MAX_BLOCK_BYTES {
            return Err("block exceeds request limits");
        }
        let separator = usize::from(!current.is_empty());
        if current.len() == MAX_TOP_LEVEL_BLOCKS
            || count + nested > MAX_NESTED_BLOCKS
            || bytes + separator + size > MAX_BLOCK_BYTES
        {
            chunks.push(std::mem::take(&mut current));
            count = 0;
            bytes = 2;
        }
        bytes += usize::from(!current.is_empty()) + size;
        count += nested;
        current.push(block);
    }
    if !current.is_empty() {
        chunks.push(current);
    }
    Ok(chunks)
}

/// Children removed from a block for a later append. `parent_path` is the
/// zero-based path through the original block tree and must be resolved to a
/// created block ID before the children are submitted.
#[derive(Debug, PartialEq)]
pub struct DeferredChildren {
    /// Path to the original parent block.
    pub parent_path: Vec<usize>,
    /// Children to append after the parent has been created.
    pub children: Vec<Value>,
}

/// Detaches unsupported deep or oversized child lists in breadth-first order.
/// The returned queue must be resolved against created block IDs by the caller.
#[must_use]
pub fn strip_deep_notion_children(blocks: &mut [Value]) -> VecDeque<DeferredChildren> {
    let mut queue = VecDeque::new();
    let mut pending: VecDeque<Vec<usize>> = (0..blocks.len()).map(|i| vec![i]).collect();
    while let Some(path) = pending.pop_front() {
        let Some(block) = block_at_mut(blocks, &path) else {
            continue;
        };
        let Some(kind) = block.get("type").and_then(Value::as_str).map(str::to_owned) else {
            continue;
        };
        let depth = path.len();
        let Some(items) = block.get_mut(&kind).and_then(|v| v.get_mut("children")) else {
            continue;
        };
        let Some(array) = items.as_array_mut() else {
            continue;
        };
        let descendants: usize = array.iter().map(|v| 1 + nested_count(v)).sum();
        let size = serde_json::to_vec(array.as_slice()).map_or(usize::MAX, |v| v.len());
        let defer = depth >= 3
            || (kind == "table" && array.len() > 100)
            || (kind == "column" && (array.len() > 100 || descendants > MAX_NESTED_BLOCKS))
            || (kind == "column_list" && depth >= 2)
            || (kind == "table" && depth >= 3)
            || descendants > MAX_NESTED_BLOCKS
            || size > MAX_BLOCK_BYTES;
        if defer && !array.is_empty() {
            queue.push_back(DeferredChildren {
                parent_path: path,
                children: std::mem::take(array),
            });
        } else {
            for index in 0..array.len() {
                let mut child_path = path.clone();
                child_path.push(index);
                pending.push_back(child_path);
            }
        }
    }
    queue
}

fn block_at_mut<'a>(blocks: &'a mut [Value], path: &[usize]) -> Option<&'a mut Value> {
    let (first, rest) = path.split_first()?;
    let block = blocks.get_mut(*first)?;
    if rest.is_empty() {
        return Some(block);
    }
    let kind = block.get("type")?.as_str()?.to_owned();
    let children = block.get_mut(&kind)?.get_mut("children")?.as_array_mut()?;
    block_at_mut(children, rest)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn text_split_respects_surrogate_pairs() {
        let input = format!("{}\u{1f600}x", "a".repeat(1_999));
        let parts = split_rich_text(&input);
        assert_eq!(parts, vec!["a".repeat(1_999), "\u{1f600}x".to_owned()]);
        assert_eq!(parts.concat(), input);
        assert!(
            parts
                .iter()
                .all(|part| part.encode_utf16().count() <= 2_000)
        );
    }

    #[test]
    fn chunks_respect_count_and_reject_oversized_single_block() {
        let chunks = notion_block_chunks(vec![json!({"type":"paragraph"}); 101]);
        assert!(matches!(chunks, Ok(ref c) if c.len() == 2 && c[0].len() == 100));
        let huge = json!({"type":"paragraph", "text": "a".repeat(MAX_BLOCK_BYTES)});
        assert!(notion_block_chunks(vec![huge]).is_err());
    }

    #[test]
    fn deep_children_are_deferred_in_fifo_order() {
        let leaf = json!({"type":"paragraph", "paragraph":{"children":[{"type":"paragraph"}]}});
        let child = json!({"type":"paragraph", "paragraph":{"children":[leaf]}});
        let mut roots =
            vec![json!({"type":"paragraph", "paragraph":{"children":[child.clone(), child]}})];
        let deferred = strip_deep_notion_children(&mut roots);
        assert_eq!(deferred.len(), 2);
        assert_eq!(deferred[0].parent_path, vec![0, 0, 0]);
        assert_eq!(deferred[1].parent_path, vec![0, 1, 0]);
    }
}
