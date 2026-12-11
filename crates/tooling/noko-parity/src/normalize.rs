//! Explicit, field-scoped normalization of parity evidence.
use std::collections::HashMap;

use crate::model::Normalization;
use chrono::DateTime;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Paths whose product-specific prefixes are replaced in declared fields.
#[derive(Debug, Clone, Default)]
pub struct PathRoots {
    pub home: String,
    pub project: String,
    pub tmp: String,
}

/// A single field-scoped terminology mapping from the terms ledger.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Term {
    pub id: String,
    pub field: String,
    pub riela: String,
    pub noko: String,
    pub decision_ref: String,
}

/// Input needed to normalize evidence from each product.
#[derive(Debug, Clone, Default)]
pub struct NormalizationContext {
    pub riela_paths: PathRoots,
    pub noko_paths: PathRoots,
    pub terms: Vec<Term>,
    /// JSON pointers to timestamp arrays whose order must be nondecreasing.
    pub monotonic: Vec<String>,
}

/// Normalize two independent evidence trees with corresponding ordinal IDs.
/// Selectors are JSON pointers, or `regex:<pointer>:<pattern>` for matching
/// substrings within a string at a JSON pointer. Missing fields fail closed.
/// A `term-map:<field-or-id>` rule selects ledger entries independently of
/// the evidence pointer; plain `term-map` retains pointer-based selection.
pub fn normalize_pair(
    riela: &mut Value,
    noko: &mut Value,
    rules: &[Normalization],
    context: &NormalizationContext,
) -> Result<(), String> {
    for pointer in &context.monotonic {
        check_monotonic(riela, pointer)?;
        check_monotonic(noko, pointer)?;
    }
    let mut riela_ids = HashMap::new();
    let mut noko_ids = HashMap::new();
    for rule in rules {
        apply(
            riela,
            rule,
            &context.riela_paths,
            &context.terms,
            true,
            &mut riela_ids,
        )?;
        apply(
            noko,
            rule,
            &context.noko_paths,
            &context.terms,
            false,
            &mut noko_ids,
        )?;
    }
    Ok(())
}

fn check_monotonic(value: &Value, pointer: &str) -> Result<(), String> {
    let values = value
        .pointer(pointer)
        .and_then(Value::as_array)
        .ok_or_else(|| format!("missing timestamp array: {pointer}"))?;
    let mut previous = None;
    for value in values {
        let text = value
            .as_str()
            .ok_or_else(|| format!("invalid timestamp at {pointer}"))?;
        let current = DateTime::parse_from_rfc3339(text)
            .map_err(|_| format!("invalid timestamp at {pointer}"))?;
        if previous.is_some_and(|last| current < last) {
            return Err(format!("non-monotonic timestamp at {pointer}"));
        }
        previous = Some(current);
    }
    Ok(())
}

fn apply(
    root: &mut Value,
    rule: &Normalization,
    paths: &PathRoots,
    terms: &[Term],
    riela: bool,
    ids: &mut HashMap<String, usize>,
) -> Result<(), String> {
    let (pointer, pattern) = if let Some(selector) = rule.path.strip_prefix("regex:") {
        let (pointer, pattern) = selector
            .split_once(':')
            .ok_or_else(|| format!("invalid regex selector: {}", rule.path))?;
        (
            pointer,
            Some(Regex::new(pattern).map_err(|e| e.to_string())?),
        )
    } else {
        (rule.path.as_str(), None)
    };
    let field = root
        .pointer_mut(pointer)
        .ok_or_else(|| format!("missing normalization field: {pointer}"))?;
    if let Some(pattern) = pattern {
        let text = field
            .as_str()
            .ok_or_else(|| format!("regex field is not a string: {pointer}"))?;
        if !pattern.is_match(text) {
            return Err(format!("regex did not match field: {pointer}"));
        }
        let mut output = String::new();
        let mut end = 0;
        for m in pattern.find_iter(text) {
            output.push_str(&text[end..m.start()]);
            let mut part = Value::String(m.as_str().to_owned());
            normalize_value(&mut part, &rule.rule, pointer, paths, terms, riela, ids)?;
            output.push_str(
                part.as_str()
                    .ok_or_else(|| format!("regex rule did not yield string: {pointer}"))?,
            );
            end = m.end();
        }
        output.push_str(&text[end..]);
        *field = Value::String(output);
        return Ok(());
    }
    normalize_value(field, &rule.rule, pointer, paths, terms, riela, ids)
}

fn normalize_value(
    value: &mut Value,
    rule: &str,
    pointer: &str,
    paths: &PathRoots,
    terms: &[Term],
    riela: bool,
    ids: &mut HashMap<String, usize>,
) -> Result<(), String> {
    match rule {
        "ephemeral-id" => {
            let key = value
                .as_str()
                .ok_or_else(|| format!("ID is not a string: {pointer}"))?
                .to_owned();
            let next = ids.len() + 1;
            let id = *ids.entry(key).or_insert(next);
            *value = Value::String(format!("<ID:{id}>"));
        }
        "timestamp" => {
            if let Some(values) = value.as_array_mut() {
                for value in values {
                    normalize_value(value, rule, pointer, paths, terms, riela, ids)?;
                }
            } else {
                let timestamp = value
                    .as_str()
                    .ok_or_else(|| format!("timestamp is not a string: {pointer}"))?;
                DateTime::parse_from_rfc3339(timestamp)
                    .map_err(|_| format!("invalid timestamp at {pointer}"))?;
                *value = Value::String("<TS>".into());
            }
        }
        "path" => {
            let text = value
                .as_str()
                .ok_or_else(|| format!("path is not a string: {pointer}"))?;
            let mut roots = [
                (&paths.project, "<PROJECT>"),
                (&paths.home, "<HOME>"),
                (&paths.tmp, "<TMP>"),
            ];
            roots.sort_by_key(|(path, _)| std::cmp::Reverse(path.len()));
            let mut result = text.to_owned();
            for (path, replacement) in roots {
                if !path.is_empty() {
                    result = result.replace(path, replacement);
                }
            }
            *value = Value::String(result);
        }
        "port" => {
            let valid = value.as_u64().is_some_and(|n| (1..=65535).contains(&n))
                || value
                    .as_str()
                    .and_then(|s| s.parse::<u16>().ok())
                    .is_some_and(|n| n != 0);
            if !valid {
                return Err(format!("invalid port at {pointer}"));
            }
            *value = Value::String("<PORT>".into());
        }
        "unordered-set" => {
            let array = value
                .as_array_mut()
                .ok_or_else(|| format!("set is not an array: {pointer}"))?;
            array.sort_by_cached_key(Value::to_string);
        }
        rule if rule == "term" || rule == "term-map" || rule.starts_with("term-map:") => {
            let text = value
                .as_str()
                .ok_or_else(|| format!("term is not a string: {pointer}"))?;
            let mut result = text.to_owned();
            let mut found = false;
            let selector = rule.strip_prefix("term-map:");
            for term in terms.iter().filter(|term| match selector {
                Some(selector) => term.id == selector || term.field == selector,
                None => {
                    term.field == pointer || format!("/{}", term.field.replace('.', "/")) == pointer
                }
            }) {
                found = true;
                result = result.replace(
                    if riela { &term.riela } else { &term.noko },
                    &format!("<TERM:{}>", term.id),
                );
            }
            if !found {
                return Err(format!("no term mapping for {pointer}"));
            }
            *value = Value::String(result);
        }
        _ => return Err(format!("unknown normalization rule: {rule}")),
    }
    Ok(())
}
