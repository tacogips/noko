//! Atomic application of a strict JSON Patch subset.
use serde_json::Value;

/// One supported JSON Patch operation.
#[derive(Debug, Clone, PartialEq)]
pub enum Operation {
    Add { path: String, value: Value },
    Remove { path: String },
    Replace { path: String, value: Value },
    Test { path: String, value: Value },
}

/// Invalid pointer, operation target, or failed test.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PatchError;

fn tokens(pointer: &str) -> Result<Vec<String>, PatchError> {
    if pointer.is_empty() {
        return Ok(Vec::new());
    }
    let tail = pointer.strip_prefix('/').ok_or(PatchError)?;
    tail.split('/')
        .map(|part| {
            let mut out = String::new();
            let mut chars = part.chars();
            while let Some(c) = chars.next() {
                if c == '~' {
                    out.push(match chars.next() {
                        Some('0') => '~',
                        Some('1') => '/',
                        _ => return Err(PatchError),
                    });
                } else {
                    out.push(c);
                }
            }
            Ok(out)
        })
        .collect()
}
fn index(token: &str) -> Result<usize, PatchError> {
    if token.is_empty()
        || (token.len() > 1 && token.starts_with('0'))
        || !token.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(PatchError);
    }
    token.parse().map_err(|_| PatchError)
}
fn child<'a>(value: &'a mut Value, token: &str) -> Result<&'a mut Value, PatchError> {
    match value {
        Value::Object(map) => map.get_mut(token).ok_or(PatchError),
        Value::Array(items) => items.get_mut(index(token)?).ok_or(PatchError),
        _ => Err(PatchError),
    }
}
/// Apply all operations or preserve the original document on any failure.
pub fn apply(document: &mut Value, operations: &[Operation]) -> Result<(), PatchError> {
    let mut copy = document.clone();
    for operation in operations {
        apply_one(&mut copy, operation)?;
    }
    *document = copy;
    Ok(())
}
fn apply_one(document: &mut Value, operation: &Operation) -> Result<(), PatchError> {
    let path = match operation {
        Operation::Add { path, .. }
        | Operation::Remove { path }
        | Operation::Replace { path, .. }
        | Operation::Test { path, .. } => path,
    };
    let parts = tokens(path)?;
    if parts.is_empty() {
        return match operation {
            Operation::Add { value, .. } | Operation::Replace { value, .. } => {
                *document = value.clone();
                Ok(())
            }
            Operation::Test { value, .. } if document == value => Ok(()),
            _ => Err(PatchError),
        };
    }
    let (last, parents) = parts.split_last().ok_or(PatchError)?;
    let mut parent = document;
    for part in parents {
        parent = child(parent, part)?;
    }
    match (parent, operation) {
        (Value::Object(map), Operation::Add { value, .. }) => {
            map.insert(last.clone(), value.clone());
            Ok(())
        }
        (Value::Object(map), Operation::Remove { .. }) => {
            map.remove(last).map(|_| ()).ok_or(PatchError)
        }
        (Value::Object(map), Operation::Replace { value, .. }) => {
            *map.get_mut(last).ok_or(PatchError)? = value.clone();
            Ok(())
        }
        (Value::Object(map), Operation::Test { value, .. }) if map.get(last) == Some(value) => {
            Ok(())
        }
        (Value::Array(items), Operation::Add { value, .. }) => {
            let i = if last == "-" {
                items.len()
            } else {
                index(last)?
            };
            if i > items.len() {
                return Err(PatchError);
            }
            items.insert(i, value.clone());
            Ok(())
        }
        (Value::Array(items), Operation::Remove { .. }) => {
            let i = index(last)?;
            if i >= items.len() {
                return Err(PatchError);
            }
            items.remove(i);
            Ok(())
        }
        (Value::Array(items), Operation::Replace { value, .. }) => {
            *items.get_mut(index(last)?).ok_or(PatchError)? = value.clone();
            Ok(())
        }
        (Value::Array(items), Operation::Test { value, .. })
            if items.get(index(last)?) == Some(value) =>
        {
            Ok(())
        }
        _ => Err(PatchError),
    }
}
