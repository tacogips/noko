//! Offline, fail-closed validation of handover answers.
use crate::error::WorkStoreError;
pub use noko_session::outputschema::ValidatorOptions;
use noko_session::outputschema::regex_engine;
use serde_json::{Map, Value};
use std::collections::HashSet;

const MAX_DEPTH: usize = 128;

type Result<T> = std::result::Result<T, WorkStoreError>;

fn invalid(message: impl Into<String>) -> WorkStoreError {
    WorkStoreError::InvalidAnswerSchema(message.into())
}

/// Validate an object answer against the supported offline Draft 2020-12 subset.
pub fn validate_handover_answer(
    schema: &Value,
    answer: &Value,
    options: &ValidatorOptions,
) -> Result<()> {
    if !answer.is_object() {
        return Err(WorkStoreError::AnswerMustBeObject);
    }
    let validator = Validator {
        root: schema,
        options,
    };
    validator.check_schema(schema, &mut Vec::new(), 0)?;
    if validator.matches(schema, answer, 0)? {
        Ok(())
    } else {
        Err(WorkStoreError::AnswerSchemaRejected(
            "answer does not match".into(),
        ))
    }
}

struct Validator<'a> {
    root: &'a Value,
    options: &'a ValidatorOptions,
}

impl<'a> Validator<'a> {
    fn reference(&self, value: &Value) -> Result<(&'a Value, String)> {
        let reference = value
            .as_str()
            .ok_or_else(|| invalid("$ref must be a string"))?;
        if reference != "#" && !reference.starts_with("#/") {
            return Err(invalid("only local JSON Pointer references are supported"));
        }
        let pointer = &reference[1..];
        // serde_json::pointer tolerates malformed escapes; reject them explicitly.
        for segment in pointer.split('/') {
            let mut chars = segment.chars();
            while let Some(c) = chars.next() {
                if c == '~' && !matches!(chars.next(), Some('0' | '1')) {
                    return Err(invalid("invalid JSON Pointer escape"));
                }
            }
        }
        let target = self
            .root
            .pointer(pointer)
            .ok_or_else(|| invalid("unresolved $ref"))?;
        Ok((target, reference.to_owned()))
    }

    fn check_schema(&self, schema: &Value, refs: &mut Vec<String>, depth: usize) -> Result<()> {
        if depth > MAX_DEPTH {
            return Err(invalid("schema depth exceeded"));
        }
        let map = match schema {
            Value::Bool(_) => return Ok(()),
            Value::Object(map) => map,
            _ => return Err(invalid("schema must be an object or boolean")),
        };
        for (key, value) in map {
            match key.as_str() {
                "$schema" | "$id" | "$comment" | "title" | "description" => {
                    if !value.is_string() {
                        return Err(invalid(format!("{key} must be a string")));
                    }
                }
                "readOnly" | "writeOnly" | "deprecated" => {
                    if !value.is_boolean() {
                        return Err(invalid(format!("{key} must be boolean")));
                    }
                }
                "examples" => {
                    if !value.is_array() {
                        return Err(invalid("examples must be an array"));
                    }
                }
                "default" => (),
                "$ref" => {
                    let (target, reference) = self.reference(value)?;
                    if refs.contains(&reference) {
                        return Err(invalid("cyclic $ref"));
                    }
                    refs.push(reference);
                    self.check_schema(target, refs, depth + 1)?;
                    refs.pop();
                }
                "$defs" | "definitions" | "properties" | "patternProperties"
                | "dependentSchemas" => {
                    let entries = value
                        .as_object()
                        .ok_or_else(|| invalid(format!("{key} must be an object")))?;
                    for (name, child) in entries {
                        if key == "patternProperties" {
                            self.pattern(name, "")?;
                        }
                        self.check_schema(child, refs, depth + 1)?;
                    }
                }
                "additionalProperties"
                | "propertyNames"
                | "items"
                | "contains"
                | "not"
                | "if"
                | "then"
                | "else" => self.check_schema(value, refs, depth + 1)?,
                "allOf" | "anyOf" | "oneOf" | "prefixItems" => {
                    let children = value
                        .as_array()
                        .ok_or_else(|| invalid(format!("{key} must be an array")))?;
                    if children.is_empty() {
                        return Err(invalid(format!("{key} must not be empty")));
                    }
                    for child in children {
                        self.check_schema(child, refs, depth + 1)?;
                    }
                }
                "type" => {
                    let types: Vec<&str> = if let Some(t) = value.as_str() {
                        vec![t]
                    } else {
                        value
                            .as_array()
                            .ok_or_else(|| invalid("type must be a string or array"))?
                            .iter()
                            .map(|v| {
                                v.as_str()
                                    .ok_or_else(|| invalid("type entries must be strings"))
                            })
                            .collect::<Result<_>>()?
                    };
                    let mut seen = HashSet::new();
                    if types.is_empty()
                        || types.iter().any(|t| {
                            !matches!(
                                *t,
                                "null"
                                    | "boolean"
                                    | "object"
                                    | "array"
                                    | "number"
                                    | "integer"
                                    | "string"
                            ) || !seen.insert(*t)
                        })
                    {
                        return Err(invalid("invalid type"));
                    }
                }
                "required" => {
                    string_set(value, key)?;
                }
                "dependentRequired" => {
                    for required in value
                        .as_object()
                        .ok_or_else(|| invalid("dependentRequired must be an object"))?
                        .values()
                    {
                        string_set(required, key)?;
                    }
                }
                "minProperties" | "maxProperties" | "minItems" | "maxItems" | "minContains"
                | "maxContains" | "minLength" | "maxLength" => {
                    integer(value, key)?;
                }
                "minimum" | "maximum" | "exclusiveMinimum" | "exclusiveMaximum" | "multipleOf" => {
                    let n = value
                        .as_f64()
                        .filter(|n| n.is_finite())
                        .ok_or_else(|| invalid(format!("{key} must be numeric")))?;
                    if key == "multipleOf" && n <= 0.0 {
                        return Err(invalid("multipleOf must be positive"));
                    }
                }
                "pattern" => {
                    self.pattern(
                        value
                            .as_str()
                            .ok_or_else(|| invalid("pattern must be a string"))?,
                        "",
                    )?;
                }
                "uniqueItems" => {
                    if !value.is_boolean() {
                        return Err(invalid("uniqueItems must be boolean"));
                    }
                }
                "enum" => {
                    if value.as_array().is_none_or(Vec::is_empty) {
                        return Err(invalid("enum must be a nonempty array"));
                    }
                }
                "const" => (),
                _ => return Err(WorkStoreError::UnsupportedAnswerSchemaKeyword(key.clone())),
            }
        }
        Ok(())
    }

    fn pattern(&self, pattern: &str, value: &str) -> Result<bool> {
        regex_engine::matches(pattern, value, "$", self.options)
            .map_err(|error| invalid(error.to_string()))
    }

    fn matches(&self, schema: &Value, value: &Value, depth: usize) -> Result<bool> {
        if depth > MAX_DEPTH {
            return Err(invalid("validation depth exceeded"));
        }
        let map = match schema {
            Value::Bool(b) => return Ok(*b),
            Value::Object(map) => map,
            _ => return Err(invalid("invalid schema")),
        };
        let next = depth + 1;
        if let Some(reference) = map.get("$ref")
            && !self.matches(self.reference(reference)?.0, value, next)?
        {
            return Ok(false);
        }
        if let Some(types) = map.get("type") {
            let valid = if let Some(t) = types.as_str() {
                matches_type(t, value)
            } else {
                types.as_array().is_some_and(|types| {
                    types
                        .iter()
                        .any(|t| t.as_str().is_some_and(|t| matches_type(t, value)))
                })
            };
            if !valid {
                return Ok(false);
            }
        }
        if map.get("const").is_some_and(|v| !json_equal(v, value))
            || map.get("enum").is_some_and(|v| {
                !v.as_array()
                    .is_some_and(|a| a.iter().any(|v| json_equal(v, value)))
            })
        {
            return Ok(false);
        }
        for (key, rule) in [("allOf", 0), ("anyOf", 1), ("oneOf", 2)] {
            if let Some(children) = map.get(key).and_then(Value::as_array) {
                let mut count = 0;
                for child in children {
                    if self.matches(child, value, next)? {
                        count += 1;
                    }
                }
                if (rule == 0 && count != children.len())
                    || (rule == 1 && count == 0)
                    || (rule == 2 && count != 1)
                {
                    return Ok(false);
                }
            }
        }
        if let Some(not) = map.get("not")
            && self.matches(not, value, next)?
        {
            return Ok(false);
        }
        if let Some(condition) = map.get("if") {
            let selected = if self.matches(condition, value, next)? {
                "then"
            } else {
                "else"
            };
            if let Some(branch) = map.get(selected)
                && !self.matches(branch, value, next)?
            {
                return Ok(false);
            }
        }
        if let Some(object) = value.as_object()
            && !self.object(map, object, next)?
        {
            return Ok(false);
        }
        if let Some(array) = value.as_array()
            && !self.array(map, array, next)?
        {
            return Ok(false);
        }
        if let Some(string) = value.as_str() {
            if !length_valid(map, string.chars().count(), "minLength", "maxLength") {
                return Ok(false);
            }
            if let Some(pattern) = map.get("pattern").and_then(Value::as_str)
                && !self.pattern(pattern, string)?
            {
                return Ok(false);
            }
        }
        if let Value::Number(number) = value {
            let number = Decimal::new(number);
            for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] {
                if let Some(Value::Number(bound)) = map.get(key) {
                    let ordering = number.compare(&Decimal::new(bound));
                    let fails = match key {
                        "minimum" => ordering.is_lt(),
                        "maximum" => ordering.is_gt(),
                        "exclusiveMinimum" => !ordering.is_gt(),
                        _ => !ordering.is_lt(),
                    };
                    if fails {
                        return Ok(false);
                    }
                }
            }
            if let Some(Value::Number(divisor)) = map.get("multipleOf")
                && !number.multiple_of(&Decimal::new(divisor))
            {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn object(
        &self,
        schema: &Map<String, Value>,
        object: &Map<String, Value>,
        depth: usize,
    ) -> Result<bool> {
        if !length_valid(schema, object.len(), "minProperties", "maxProperties") {
            return Ok(false);
        }
        if let Some(required) = schema.get("required").and_then(Value::as_array)
            && required
                .iter()
                .any(|key| key.as_str().is_some_and(|key| !object.contains_key(key)))
        {
            return Ok(false);
        }
        if let Some(deps) = schema.get("dependentRequired").and_then(Value::as_object) {
            for (key, required) in deps {
                if object.contains_key(key)
                    && required.as_array().is_some_and(|values| {
                        values
                            .iter()
                            .any(|v| v.as_str().is_some_and(|v| !object.contains_key(v)))
                    })
                {
                    return Ok(false);
                }
            }
        }
        if let Some(deps) = schema.get("dependentSchemas").and_then(Value::as_object) {
            for (key, child) in deps {
                if object.contains_key(key)
                    && !self.matches(child, &Value::Object(object.clone()), depth)?
                {
                    return Ok(false);
                }
            }
        }
        let properties = schema.get("properties").and_then(Value::as_object);
        let patterns = schema.get("patternProperties").and_then(Value::as_object);
        for (key, value) in object {
            if let Some(names) = schema.get("propertyNames")
                && !self.matches(names, &Value::String(key.clone()), depth)?
            {
                return Ok(false);
            }
            let mut covered = false;
            if let Some(child) = properties.and_then(|p| p.get(key)) {
                covered = true;
                if !self.matches(child, value, depth)? {
                    return Ok(false);
                }
            }
            if let Some(patterns) = patterns {
                for (pattern, child) in patterns {
                    if self.pattern(pattern, key)? {
                        covered = true;
                        if !self.matches(child, value, depth)? {
                            return Ok(false);
                        }
                    }
                }
            }
            if !covered
                && let Some(child) = schema.get("additionalProperties")
                && !self.matches(child, value, depth)?
            {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn array(&self, schema: &Map<String, Value>, array: &[Value], depth: usize) -> Result<bool> {
        if !length_valid(schema, array.len(), "minItems", "maxItems") {
            return Ok(false);
        }
        if schema.get("uniqueItems").and_then(Value::as_bool) == Some(true) {
            for i in 0..array.len() {
                if array[..i].iter().any(|v| json_equal(v, &array[i])) {
                    return Ok(false);
                }
            }
        }
        let prefix = schema.get("prefixItems").and_then(Value::as_array);
        for (index, value) in array.iter().enumerate() {
            let child = prefix.and_then(|p| p.get(index)).or_else(|| {
                if index >= prefix.map_or(0, Vec::len) {
                    schema.get("items")
                } else {
                    None
                }
            });
            if let Some(child) = child
                && !self.matches(child, value, depth)?
            {
                return Ok(false);
            }
        }
        if let Some(contains) = schema.get("contains") {
            let mut count = 0;
            for item in array {
                if self.matches(contains, item, depth)? {
                    count += 1;
                }
            }
            let min = schema
                .get("minContains")
                .and_then(|v| integer(v, "minContains").ok())
                .unwrap_or(1);
            let max = schema
                .get("maxContains")
                .and_then(|v| integer(v, "maxContains").ok())
                .unwrap_or(u64::MAX);
            if (count as u64) < min || (count as u64) > max {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

fn string_set(value: &Value, key: &str) -> Result<()> {
    let values = value
        .as_array()
        .ok_or_else(|| invalid(format!("{key} must be an array")))?;
    let mut seen = HashSet::new();
    for value in values {
        let value = value
            .as_str()
            .ok_or_else(|| invalid(format!("{key} entries must be strings")))?;
        if !seen.insert(value) {
            return Err(invalid(format!("{key} has duplicate entries")));
        }
    }
    Ok(())
}
fn integer(value: &Value, key: &str) -> Result<u64> {
    let Value::Number(number) = value else {
        return Err(invalid(format!("{key} must be a nonnegative integer")));
    };
    let decimal = Decimal::new(number);
    if decimal.negative || decimal.exponent < 0 {
        return Err(invalid(format!("{key} must be a nonnegative integer")));
    }
    let mut result = 0_u64;
    for digit in decimal.digits {
        result = result.saturating_mul(10).saturating_add(u64::from(digit));
    }
    for _ in 0..decimal.exponent {
        result = result.saturating_mul(10);
    }
    Ok(result)
}
fn length_valid(map: &Map<String, Value>, len: usize, min: &str, max: &str) -> bool {
    let n = u64::try_from(len).unwrap_or(u64::MAX);
    n >= map.get(min).and_then(|v| integer(v, min).ok()).unwrap_or(0)
        && n <= map
            .get(max)
            .and_then(|v| integer(v, max).ok())
            .unwrap_or(u64::MAX)
}
fn matches_type(kind: &str, value: &Value) -> bool {
    match kind {
        "null" => value.is_null(),
        "boolean" => value.is_boolean(),
        "object" => value.is_object(),
        "array" => value.is_array(),
        "string" => value.is_string(),
        "number" => value.is_number(),
        "integer" => value
            .as_number()
            .is_some_and(|n| Decimal::new(n).exponent >= 0),
        _ => false,
    }
}
fn json_equal(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => Decimal::new(a).compare(&Decimal::new(b)).is_eq(),
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| json_equal(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(k, v)| b.get(k).is_some_and(|other| json_equal(v, other)))
        }
        _ => a == b,
    }
}

// serde_json's stored number representation is interpreted as an exact decimal.
// Digits are normalized so exponent arithmetic and long division cannot overflow.
struct Decimal {
    negative: bool,
    digits: Vec<u8>,
    exponent: i32,
}
impl Decimal {
    fn new(number: &serde_json::Number) -> Self {
        let text = number.to_string();
        let (negative, text) = text
            .strip_prefix('-')
            .map_or((false, text.as_str()), |v| (true, v));
        let (mantissa, exp) = text.split_once(['e', 'E']).unwrap_or((text, "0"));
        let fraction = mantissa.split_once('.').map_or(0, |(_, f)| f.len());
        let mut exponent = exp.parse::<i32>().unwrap_or(0) - i32::try_from(fraction).unwrap_or(0);
        let mut digits: Vec<u8> = mantissa
            .bytes()
            .filter(|c| c.is_ascii_digit())
            .map(|c| c - b'0')
            .collect();
        normalize_digits(&mut digits);
        while digits.len() > 1 && digits.last() == Some(&0) {
            digits.pop();
            exponent += 1;
        }
        if digits.iter().all(|d| *d == 0) {
            return Self {
                negative: false,
                digits: vec![0],
                exponent: 0,
            };
        }
        Self {
            negative,
            digits,
            exponent,
        }
    }
    fn compare(&self, other: &Self) -> std::cmp::Ordering {
        use std::cmp::Ordering;
        if self.negative != other.negative {
            return if self.negative {
                Ordering::Less
            } else {
                Ordering::Greater
            };
        }
        if self.digits == [0] || other.digits == [0] {
            let result = (self.digits != [0]).cmp(&(other.digits != [0]));
            return if self.negative {
                result.reverse()
            } else {
                result
            };
        }
        let width = (self.digits.len() as i32 + self.exponent)
            .cmp(&(other.digits.len() as i32 + other.exponent));
        let result = if width == Ordering::Equal {
            (0..self.digits.len().max(other.digits.len()))
                .map(|i| {
                    self.digits
                        .get(i)
                        .copied()
                        .unwrap_or(0)
                        .cmp(&other.digits.get(i).copied().unwrap_or(0))
                })
                .find(|c| !c.is_eq())
                .unwrap_or(Ordering::Equal)
        } else {
            width
        };
        if self.negative {
            result.reverse()
        } else {
            result
        }
    }
    fn multiple_of(&self, other: &Self) -> bool {
        if self.digits == [0] {
            return true;
        }
        if other.digits == [0] {
            return false;
        }
        let scale = self.exponent - other.exponent;
        let mut numerator = self.digits.clone();
        let mut denominator = other.digits.clone();
        if scale >= 0 {
            numerator.extend(std::iter::repeat_n(0, scale as usize));
        } else {
            denominator.extend(std::iter::repeat_n(0, (-scale) as usize));
        }
        let mut remainder = vec![0];
        for digit in numerator {
            if remainder == [0] {
                remainder.clear();
            }
            remainder.push(digit);
            while digits_ge(&remainder, &denominator) {
                subtract_digits(&mut remainder, &denominator);
            }
        }
        remainder == [0]
    }
}
fn digits_ge(a: &[u8], b: &[u8]) -> bool {
    a.len() > b.len() || (a.len() == b.len() && a >= b)
}
fn subtract_digits(a: &mut Vec<u8>, b: &[u8]) {
    let mut borrow = 0_i16;
    for offset in 0..a.len() {
        let index = a.len() - 1 - offset;
        let subtrahend = b
            .len()
            .checked_sub(offset + 1)
            .map_or(0, |i| i16::from(b[i]));
        let mut digit = i16::from(a[index]) - subtrahend - borrow;
        borrow = i16::from(digit < 0);
        if digit < 0 {
            digit += 10;
        }
        a[index] = digit as u8;
    }
    normalize_digits(a);
}

fn normalize_digits(digits: &mut Vec<u8>) {
    let prefix = digits
        .iter()
        .take(digits.len().saturating_sub(1))
        .take_while(|digit| **digit == 0)
        .count();
    digits.drain(..prefix);
}
