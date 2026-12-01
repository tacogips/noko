use std::collections::{HashMap, HashSet};

use icu_normalizer::DecomposingNormalizer;
use noko_session::AdapterError;
use serde_json::{Map, Value, json};

use super::{Budget, MAX_BYTES, allowed, invalid, validate_payload};

type Result<T> = std::result::Result<T, AdapterError>;
const TRANSFORM_BYTES: usize = 8 * 1024 * 1024;

fn transform_bounded(value: &Value) -> Result<()> {
    super::check_depth(value, 0)?;
    Budget(TRANSFORM_BYTES).charge_value(value)
}

// JSONValue decodes integral numbers into Int64 before trying Double.
fn decoded_integer(number: &serde_json::Number) -> Option<i64> {
    if let Some(value) = number.as_i64() {
        return Some(value);
    }
    if number.is_u64() {
        return None;
    }
    let value = number.as_f64()?;
    if value.fract() == 0.0
        && (-9_223_372_036_854_775_808.0..9_223_372_036_854_775_808.0).contains(&value)
    {
        Some(value as i64)
    } else {
        None
    }
}

fn canonical_equal(a: &str, b: &str) -> bool {
    let nfd = DecomposingNormalizer::new_nfd();
    nfd.normalize_iter(a.chars())
        .eq(nfd.normalize_iter(b.chars()))
}

// Account for both normalized bytes and the allocation overhead per key.
fn normalized_key(key: &str, budget: &mut Budget) -> Result<String> {
    budget.charge(std::mem::size_of::<String>() * 2)?;
    let mut normalized = String::new();
    for ch in DecomposingNormalizer::new_nfd().normalize_iter(key.chars()) {
        budget.charge(ch.len_utf8())?;
        normalized.push(ch);
    }
    Ok(normalized)
}

// serde_json has already discarded exact duplicate spellings and authored order.
// Reject distinct spellings that collide canonically instead of choosing an order.
fn validate_keys(value: &Value, budget: &mut Budget) -> Result<()> {
    budget.charge(1)?;
    match value {
        Value::Object(map) => {
            let mut keys = HashSet::new();
            for (key, value) in map {
                if !keys.insert(normalized_key(key, budget)?) {
                    return Err(invalid());
                }
                validate_keys(value, budget)?;
            }
        }
        Value::Array(values) => {
            for value in values {
                validate_keys(value, budget)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn json_equal(left: &Value, right: &Value, budget: &mut Budget) -> Result<bool> {
    budget.charge(1)?;
    Ok(match (left, right) {
        (Value::Number(a), Value::Number(b)) => match (decoded_integer(a), decoded_integer(b)) {
            (Some(a), Some(b)) => a == b,
            (None, None) => a.as_f64() == b.as_f64(),
            (Some(i), None) | (None, Some(i)) => {
                let float = if decoded_integer(a).is_none() {
                    a.as_f64()
                } else {
                    b.as_f64()
                };
                i.unsigned_abs() <= 9_007_199_254_740_992
                    && float.is_some_and(|n| n.fract() == 0.0 && n == i as f64)
            }
        },
        (Value::String(a), Value::String(b)) => {
            budget.charge(a.len().saturating_add(b.len()))?;
            canonical_equal(a, b)
        }
        (Value::Array(a), Value::Array(b)) => {
            if a.len() != b.len() {
                return Ok(false);
            }
            for (a, b) in a.iter().zip(b) {
                if !json_equal(a, b, budget)? {
                    return Ok(false);
                }
            }
            true
        }
        (Value::Object(a), Value::Object(b)) => {
            if a.len() != b.len() {
                return Ok(false);
            }
            let mut indexed = HashMap::new();
            for (key, value) in a {
                if indexed
                    .insert(normalized_key(key, budget)?, value)
                    .is_some()
                {
                    return Err(invalid());
                }
            }
            for (key, value) in b {
                let Some(other) = indexed.remove(&normalized_key(key, budget)?) else {
                    return Ok(false);
                };
                if !json_equal(other, value, budget)? {
                    return Ok(false);
                }
            }
            true
        }
        _ => left == right,
    })
}

#[derive(Hash, Eq, PartialEq)]
enum DistinctKey {
    String(String),
    Integer(i64),
}

pub(super) fn pointer(path: &Value) -> Result<Vec<String>> {
    let path = path
        .as_str()
        .filter(|s| s.len() <= 4096)
        .ok_or_else(invalid)?;
    if path.is_empty() {
        return Ok(Vec::new());
    }
    let raw = path.strip_prefix('/').ok_or_else(invalid)?;
    let mut result = Vec::new();
    for part in raw.split('/') {
        if result.len() == 64 {
            return Err(invalid());
        }
        let mut decoded = String::new();
        let mut chars = part.chars();
        while let Some(c) = chars.next() {
            if c == '~' {
                decoded.push(match chars.next() {
                    Some('0') => '~',
                    Some('1') => '/',
                    _ => return Err(invalid()),
                });
            } else {
                decoded.push(c);
            }
        }
        result.push(decoded);
    }
    Ok(result)
}
fn lookup_impl<'a>(mut value: &'a Value, path: &[String], canonical: bool) -> Option<&'a Value> {
    for part in path {
        value = match value {
            Value::Object(map) => {
                if canonical {
                    map.iter()
                        .find(|(key, _)| canonical_equal(key, part))
                        .map(|(_, value)| value)?
                } else {
                    map.get(part)?
                }
            }
            Value::Array(items) => {
                let n = part.parse::<usize>().ok()?;
                if n.to_string() != *part {
                    return None;
                }
                items.get(n)?
            }
            _ => return None,
        };
    }
    Some(value)
}

pub(super) fn lookup<'a>(value: &'a Value, path: &[String]) -> Option<&'a Value> {
    lookup_impl(value, path, true)
}

#[derive(Clone)]
enum Selection {
    Value(Vec<String>),
    NonEmpty(Vec<String>),
    Fields(Vec<String>, Projection),
    Values(Vec<String>, Projection),
}
#[derive(Clone)]
struct Projection(Vec<(String, Selection)>);
impl Projection {
    fn parse(value: &Value, depth: usize) -> Result<Self> {
        let fields = value
            .as_object()
            .filter(|m| m.len() <= 256 && depth <= 16)
            .ok_or_else(invalid)?;
        let mut result = Vec::new();
        for (key, spec) in fields {
            let selection = if spec.is_string() {
                Selection::Value(pointer(spec)?)
            } else {
                let m = spec.as_object().ok_or_else(invalid)?;
                if m.len() == 1 && m.contains_key("nonEmpty") {
                    Selection::NonEmpty(pointer(&m["nonEmpty"])?)
                } else if m.len() == 2 && m.contains_key("from") {
                    let path = pointer(&m["from"])?;
                    if let Some(fields) = m.get("fields") {
                        Selection::Fields(path, Self::parse(fields, depth + 1)?)
                    } else if let Some(values) = m.get("mapValues") {
                        Selection::Values(path, Self::parse(values, depth + 1)?)
                    } else {
                        return Err(invalid());
                    }
                } else {
                    return Err(invalid());
                }
            };
            result.push((key.clone(), selection));
        }
        Ok(Self(result))
    }
    fn run(
        &self,
        input: &Value,
        work: &mut usize,
        budget: &mut Budget,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Value> {
        tick(work, cancelled)?;
        if !input.is_object() {
            return Err(invalid());
        }
        budget.charge(2)?;
        let mut out = Map::new();
        for (key, selection) in &self.0 {
            tick(work, cancelled)?;
            let (path, kind) = match selection {
                Selection::Value(p) => (p, 0),
                Selection::NonEmpty(p) => (p, 1),
                Selection::Fields(p, _) => (p, 2),
                Selection::Values(p, _) => (p, 3),
            };
            let found = lookup(input, path);
            if found.is_none() && kind != 1 {
                continue;
            }
            budget.charge(usize::from(!out.is_empty()) + 1)?;
            budget.charge_string(key)?;
            let value = if kind == 1 {
                let b = match found {
                    None | Some(Value::Null) => false,
                    Some(Value::Array(v)) => !v.is_empty(),
                    Some(Value::Object(v)) => !v.is_empty(),
                    _ => return Err(invalid()),
                };
                budget.clone_value(&Value::Bool(b), 0)?
            } else if matches!(found, Some(Value::Null)) {
                budget.clone_value(&Value::Null, 0)?
            } else {
                let found = found.ok_or_else(invalid)?;
                match selection {
                    Selection::Value(_) => budget.clone_value(found, 0)?,
                    Selection::Fields(_, plan) => plan.run(found, work, budget, cancelled)?,
                    Selection::Values(_, plan) => {
                        let values = found
                            .as_object()
                            .filter(|v| v.len() <= 10_000)
                            .ok_or_else(invalid)?;
                        budget.charge(2)?;
                        let mut result = Map::new();
                        for (name, value) in values {
                            budget.charge(usize::from(!result.is_empty()) + 1)?;
                            budget.charge_string(name)?;
                            result.insert(name.clone(), plan.run(value, work, budget, cancelled)?);
                        }
                        Value::Object(result)
                    }
                    Selection::NonEmpty(_) => return Err(invalid()),
                }
            };
            out.insert(key.clone(), value);
        }
        Ok(Value::Object(out))
    }
}
fn tick(work: &mut usize, cancelled: &dyn Fn() -> bool) -> Result<()> {
    if cancelled() {
        return Err(AdapterError("plugin invocation cancelled".into()));
    }
    if *work == 0 {
        return Err(invalid());
    }
    *work -= 1;
    Ok(())
}

enum Source {
    Path(Vec<String>, Option<Value>),
    Literal(Value),
}
enum Operation {
    Pick(Vec<String>),
    Project(Projection),
    Map(Vec<(String, Source)>),
    Filter(Vec<String>, Value),
    Unique(Vec<String>),
    Take(usize),
}
fn source(v: &Value) -> Result<Source> {
    if v.is_string() {
        return Ok(Source::Path(pointer(v)?, None));
    }
    let m = v.as_object().ok_or_else(invalid)?;
    if m.len() == 1 && m.contains_key("literal") {
        return Ok(Source::Literal(m["literal"].clone()));
    }
    if !allowed(m, &["path", "default"]) {
        return Err(invalid());
    }
    Ok(Source::Path(
        pointer(m.get("path").ok_or_else(invalid)?)?,
        m.get("default").cloned(),
    ))
}
fn compile(steps: &Value) -> Result<Vec<Operation>> {
    transform_bounded(steps)?;
    let steps = steps
        .as_array()
        .filter(|s| s.len() <= 32)
        .ok_or_else(invalid)?;
    steps
        .iter()
        .map(|step| {
            let m = step
                .as_object()
                .filter(|m| m.len() == 1)
                .ok_or_else(invalid)?;
            let (name, arg) = m.iter().next().ok_or_else(invalid)?;
            Ok(match name.as_str() {
                "pick" => Operation::Pick(pointer(arg)?),
                "project" => Operation::Project(Projection::parse(arg, 0)?),
                "map" => {
                    let fields = arg
                        .as_object()
                        .filter(|m| m.len() <= 256)
                        .ok_or_else(invalid)?;
                    Operation::Map(
                        fields
                            .iter()
                            .map(|(k, v)| Ok((k.clone(), source(v)?)))
                            .collect::<Result<_>>()?,
                    )
                }
                "filter" => {
                    let m = arg
                        .as_object()
                        .filter(|m| {
                            m.len() == 2 && m.contains_key("path") && m.contains_key("equals")
                        })
                        .ok_or_else(invalid)?;
                    Operation::Filter(pointer(&m["path"])?, m["equals"].clone())
                }
                "unique" => Operation::Unique(pointer(arg)?),
                "take" => Operation::Take(
                    arg.as_number()
                        .and_then(decoded_integer)
                        .filter(|n| (0..=10_000).contains(n))
                        .ok_or_else(invalid)? as usize,
                ),
                _ => return Err(invalid()),
            })
        })
        .collect()
}

pub(crate) fn validate_postprocess(steps: &Value) -> Result<()> {
    let mut budget = Budget(TRANSFORM_BYTES);
    validate_keys(steps, &mut budget)?;
    compile(steps).map(|_| ())
}

pub(crate) fn postprocess(
    input: &Value,
    steps: &Value,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value> {
    let config = Map::from_iter([
        (String::from("input"), input.clone()),
        (String::from("steps"), steps.clone()),
    ]);
    let output = transform_inner(&config, cancelled, false)?;
    output.get("value").cloned().ok_or_else(invalid)
}

pub(super) fn transform(
    config: &Map<String, Value>,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value> {
    transform_inner(config, cancelled, true)
}

fn transform_inner(
    config: &Map<String, Value>,
    cancelled: &dyn Fn() -> bool,
    check_input: bool,
) -> Result<Value> {
    if !allowed(config, &["input", "steps", "jsonSchema"]) {
        return Err(invalid());
    }
    let input = config.get("input").ok_or_else(invalid)?;
    if check_input {
        transform_bounded(input)?;
    }
    let steps = config.get("steps").ok_or_else(invalid)?;
    transform_bounded(steps)?;
    let mut validation_budget = Budget(TRANSFORM_BYTES);
    if check_input {
        validate_keys(input, &mut validation_budget)?;
    }
    validate_keys(steps, &mut validation_budget)?;
    let ops = compile(steps)?;
    let mut current = if check_input {
        Budget(TRANSFORM_BYTES).clone_value(input, 0)?
    } else {
        input.clone()
    };
    for op in ops {
        if cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        let mut budget = Budget(TRANSFORM_BYTES);
        current = match op {
            Operation::Pick(path) => {
                budget.clone_value(lookup(&current, &path).ok_or_else(invalid)?, 0)?
            }
            Operation::Project(plan) => plan.run(&current, &mut 100_000, &mut budget, cancelled)?,
            other => {
                let items = current
                    .as_array()
                    .filter(|v| v.len() <= 10_000)
                    .ok_or_else(invalid)?;
                budget.charge(2)?;
                let mut result = Vec::new();
                let mut seen = HashSet::new();
                let mut key_budget = Budget(TRANSFORM_BYTES);
                for item in items {
                    if cancelled() {
                        return Err(AdapterError("plugin invocation cancelled".into()));
                    }
                    let include = match &other {
                        Operation::Filter(path, value) => match lookup(item, path) {
                            Some(found) => json_equal(found, value, &mut key_budget)?,
                            None => false,
                        },
                        Operation::Unique(path) => {
                            let key = lookup(item, path).ok_or_else(invalid)?;
                            let key = match key {
                                Value::String(value) => {
                                    let mut normalized = String::new();
                                    for ch in DecomposingNormalizer::new_nfd()
                                        .normalize_iter(value.chars())
                                    {
                                        key_budget.charge(ch.len_utf8())?;
                                        normalized.push(ch);
                                    }
                                    DistinctKey::String(normalized)
                                }
                                Value::Number(value) => DistinctKey::Integer(
                                    decoded_integer(value).ok_or_else(invalid)?,
                                ),
                                _ => return Err(invalid()),
                            };
                            seen.insert(key)
                        }
                        Operation::Take(n) => result.len() < *n,
                        Operation::Map(_) => true,
                        _ => return Err(invalid()),
                    };
                    if !include {
                        continue;
                    }
                    budget.charge(usize::from(!result.is_empty()))?;
                    let value = if let Operation::Map(fields) = &other {
                        budget.charge(2)?;
                        let mut mapped = Map::new();
                        for (key, source) in fields {
                            budget.charge(usize::from(!mapped.is_empty()) + 1)?;
                            budget.charge_string(key)?;
                            let value = match source {
                                Source::Path(path, default) => lookup(item, path)
                                    .or(default.as_ref())
                                    .unwrap_or(&Value::Null),
                                Source::Literal(v) => v,
                            };
                            mapped.insert(key.clone(), budget.clone_value(value, 0)?);
                        }
                        Value::Object(mapped)
                    } else {
                        budget.clone_value(item, 0)?
                    };
                    result.push(value);
                }
                Value::Array(result)
            }
        };
    }
    let mut output_budget = Budget(MAX_BYTES);
    output_budget.charge(b"{\"value\":}".len())?;
    let value = output_budget.clone_value(&current, 0)?;
    let output = json!({"value": value});
    validate_payload(config, &output)?;
    Ok(output)
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
enum SortKey<'a> {
    Rank(usize),
    Text(&'a str),
}
struct Condition {
    path: Vec<String>,
    values: HashSet<String>,
    exclude: bool,
}
struct Order {
    path: Vec<String>,
    default: Option<String>,
    rank: Option<HashMap<String, usize>>,
}
fn specs<'a>(config: &'a Map<String, Value>, key: &str) -> Result<&'a [Value]> {
    match config.get(key) {
        None => Ok(&[]),
        Some(Value::Array(v)) if v.len() <= 16 => Ok(v),
        _ => Err(invalid()),
    }
}
fn condition(value: &Value) -> Result<Condition> {
    let m = value
        .as_object()
        .filter(|m| m.len() == 2)
        .ok_or_else(invalid)?;
    let path = pointer(m.get("path").ok_or_else(invalid)?)?;
    let (values, exclude) = if let Some(v) = m.get("equals") {
        (vec![v.as_str().ok_or_else(invalid)?.to_owned()], false)
    } else {
        let (v, exclude) = if let Some(v) = m.get("in") {
            (v, false)
        } else {
            (m.get("notIn").ok_or_else(invalid)?, true)
        };
        let values = v
            .as_array()
            .filter(|v| v.len() <= 10_000)
            .ok_or_else(invalid)?;
        (
            values
                .iter()
                .map(|v| v.as_str().map(str::to_owned).ok_or_else(invalid))
                .collect::<Result<Vec<_>>>()?,
            exclude,
        )
    };
    Ok(Condition {
        path,
        values: values.into_iter().collect(),
        exclude,
    })
}
fn order(value: &Value) -> Result<Order> {
    let m = value
        .as_object()
        .filter(|m| allowed(m, &["path", "default", "rank"]))
        .ok_or_else(invalid)?;
    let path = pointer(m.get("path").ok_or_else(invalid)?)?;
    let default = m
        .get("default")
        .map(|v| v.as_str().map(str::to_owned).ok_or_else(invalid))
        .transpose()?;
    let rank = m
        .get("rank")
        .map(|v| {
            let values = v
                .as_array()
                .filter(|v| v.len() <= 256)
                .ok_or_else(invalid)?;
            let mut result = HashMap::new();
            for (i, value) in values.iter().enumerate() {
                if result
                    .insert(value.as_str().ok_or_else(invalid)?.to_owned(), i)
                    .is_some()
                {
                    return Err(invalid());
                }
            }
            Ok(result)
        })
        .transpose()?;
    Ok(Order {
        path,
        default,
        rank,
    })
}
pub(super) fn select(config: &Map<String, Value>, cancelled: &dyn Fn() -> bool) -> Result<Value> {
    if !allowed(config, &["items", "whereAll", "sortBy", "limit"]) {
        return Err(invalid());
    }
    for value in config.values() {
        super::check_depth(value, 0)?;
    }
    serde_json::to_writer(&mut Budget(MAX_BYTES), config).map_err(|_| invalid())?;
    let items = config
        .get("items")
        .and_then(Value::as_array)
        .filter(|v| v.len() <= 10_000)
        .ok_or_else(invalid)?;
    let limit = match config.get("limit") {
        None => 10_000,
        Some(value) => value
            .as_number()
            .and_then(decoded_integer)
            .filter(|n| (0..=10_000).contains(n))
            .ok_or_else(invalid)? as usize,
    };
    let conditions = specs(config, "whereAll")?
        .iter()
        .map(condition)
        .collect::<Result<Vec<_>>>()?;
    let orders = specs(config, "sortBy")?
        .iter()
        .map(order)
        .collect::<Result<Vec<_>>>()?;
    let mut rows = Vec::new();
    for (index, item) in items.iter().enumerate() {
        if cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        let mut accepted = true;
        for condition in &conditions {
            let value = lookup_impl(item, &condition.path, false)
                .and_then(Value::as_str)
                .ok_or_else(invalid)?;
            accepted &= condition.values.contains(value) != condition.exclude;
        }
        let mut keys = Vec::new();
        for order in &orders {
            let value = lookup_impl(item, &order.path, false)
                .or_else(|| order.default.as_ref().map(|_| &Value::Null));
            let text = match value {
                Some(Value::String(s)) => s.as_str(),
                Some(Value::Null) if lookup_impl(item, &order.path, false).is_none() => {
                    order.default.as_deref().ok_or_else(invalid)?
                }
                _ => return Err(invalid()),
            };
            keys.push(if let Some(rank) = &order.rank {
                SortKey::Rank(*rank.get(text).unwrap_or(&rank.len()))
            } else {
                SortKey::Text(text)
            });
        }
        if accepted {
            rows.push((index, keys));
        }
    }
    rows.sort_by(|a, b| a.1.cmp(&b.1).then(a.0.cmp(&b.0)));
    if cancelled() {
        return Err(AdapterError("plugin invocation cancelled".into()));
    }
    let mut budget = Budget(MAX_BYTES);
    budget.charge(b"{\"items\":[],\"matchedCount\":,\"inputCount\":}".len())?;
    serde_json::to_writer(&mut budget, &rows.len()).map_err(|_| invalid())?;
    serde_json::to_writer(&mut budget, &items.len()).map_err(|_| invalid())?;
    let mut selected = Vec::new();
    for (index, _) in rows.iter().take(limit) {
        budget.charge(usize::from(!selected.is_empty()))?;
        selected.push(budget.clone_value(&items[*index], 0)?);
    }
    Ok(json!({"items":selected,"matchedCount":rows.len(),"inputCount":items.len()}))
}
