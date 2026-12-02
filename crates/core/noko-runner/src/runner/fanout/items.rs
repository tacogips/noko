//! Expansion and global input bounds for every fanout shape.
use super::{Budget, MAX_BRANCHES, MAX_INPUT_BYTES, WaveError};
use noko_workflow::fanout::{Branch, FanoutDeclaration, FanoutError, extract_items};
use serde_json::Value;

pub(super) fn items<'a>(
    declaration: &FanoutDeclaration,
    input: &'a Value,
) -> Result<&'a [Value], WaveError> {
    serde_json::to_writer(&mut Budget(MAX_INPUT_BYTES), input)
        .map_err(|_| WaveError::InputBound)?;
    let items = extract_items(
        input,
        declaration
            .items_from
            .as_deref()
            .ok_or(FanoutError::MissingDeclaration)?,
    )?;
    // MAX_BRANCHES applies globally, including explicit and dynamic graphs.
    if items.len() > MAX_BRANCHES || declaration.branches.len() > MAX_BRANCHES {
        return Err(WaveError::InputBound);
    }
    Ok(items)
}

pub(super) fn expand(count: usize) -> Vec<Branch> {
    (0..count)
        .map(|index| Branch {
            id: index.to_string(),
            depends_on: Vec::new(),
        })
        .collect()
}
