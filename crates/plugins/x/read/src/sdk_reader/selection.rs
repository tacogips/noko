//! Structured workflow selections share the typed GraphQL field validator.

use noko_tool_kit::graphql::{LIMIT_SELECTIONS, ast::Field};
use serde_json::{Map, Value};

use crate::graphql_read::Projection;

const MAX_DEPTH: usize = 16;
const MAX_FIELDS: usize = 256;
const MAX_PATH_BYTES: usize = 4096;

pub(super) fn parse(
    config: &Value,
    operation: &'static str,
) -> Result<Option<Projection>, &'static str> {
    let paths;
    let selection = if let Some(select) = config.get("select") {
        select.as_object().ok_or("select must be an object")?
    } else if let Some(selection) = config.get("selection") {
        paths = dotted_fields(selection)?;
        &paths
    } else {
        return Ok(None);
    };
    let mut budget = LIMIT_SELECTIONS;
    let fields = parse_fields(selection, 0, &mut budget)?;
    Projection::from_selection(operation, fields)
        .map(Some)
        .map_err(|_| "unsupported structured read selection")
}

fn dotted_fields(selection: &Value) -> Result<Map<String, Value>, &'static str> {
    let paths = selection
        .as_array()
        .filter(|paths| (1..=MAX_FIELDS).contains(&paths.len()))
        .ok_or("selection must contain 1 to 256 field paths")?;
    let mut fields = Map::new();
    for path in paths {
        let path = path
            .as_str()
            .filter(|path| path.len() <= MAX_PATH_BYTES)
            .ok_or("selection requires literal field paths")?;
        let parts: Vec<_> = path.split('.').take(MAX_DEPTH + 1).collect();
        if parts.len() > MAX_DEPTH || !parts.iter().all(|name| valid_name(name)) {
            return Err("selection contains an invalid field path");
        }
        insert_path(&mut fields, &parts)?;
    }
    Ok(fields)
}

fn insert_path(root: &mut Map<String, Value>, parts: &[&str]) -> Result<(), &'static str> {
    let Some((name, nested)) = parts.split_first() else {
        return Err("selection contains an invalid field path");
    };
    let conflict = "selection contains conflicting field paths";
    if nested.is_empty() {
        if root.entry(*name).or_insert(Value::Bool(true)) != &Value::Bool(true) {
            return Err(conflict);
        }
        return Ok(());
    }
    let next = root
        .entry(*name)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or(conflict)?;
    insert_path(next, nested)
}

fn parse_fields(
    input: &Map<String, Value>,
    depth: usize,
    budget: &mut usize,
) -> Result<Vec<Field>, &'static str> {
    if depth >= MAX_DEPTH || !(1..=MAX_FIELDS).contains(&input.len()) {
        return Err("select is empty or exceeds its limits");
    }
    *budget = budget
        .checked_sub(input.len())
        .ok_or("select exceeds its field limit")?;
    if input.keys().any(|name| !valid_name(name)) {
        return Err("select contains an invalid field name");
    }
    input
        .iter()
        .map(|(name, value)| {
            let selection = match value {
                Value::Bool(true) => Vec::new(),
                Value::Object(children) => parse_fields(children, depth + 1, budget)?,
                _ => return Err("select fields must be true or a nested object"),
            };
            Ok(Field {
                name: name.clone(),
                alias: None,
                arguments: Vec::new(),
                selection,
            })
        })
        .collect()
}

pub(super) fn valid_name(name: &str) -> bool {
    if name.len() > 128 || name.starts_with("__") {
        return false;
    }
    let mut bytes = name.bytes();
    bytes
        .next()
        .is_some_and(|byte| byte.is_ascii_alphabetic() || byte == b'_')
        && bytes.all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}
