//! Supported JSON Schema validation.
use super::regex_engine::{self, PatternCache};
use super::{OutputSchemaError, ValidationStatus, ValidatorOptions, grapheme};
use serde_json::Value;

/// Validate a completed output against its declared schema.
pub fn validate_output(
    schema: &Value,
    value: &Value,
    completion_passed: bool,
    options: &ValidatorOptions,
) -> Result<ValidationStatus, OutputSchemaError> {
    if !completion_passed {
        return Ok(ValidationStatus::Rejected);
    }
    validate_definition(schema)?;
    if !admits_object(schema) {
        return Err(OutputSchemaError::InvalidSchema(
            "top-level schema must admit object".into(),
        ));
    }
    Ok(
        if validate(schema, value, "$", options, &mut PatternCache::default())? {
            ValidationStatus::Accepted
        } else {
            ValidationStatus::Rejected
        },
    )
}
fn admits_object(schema: &Value) -> bool {
    let Some(object) = schema.as_object() else {
        return false;
    };
    if let Some(kind) = object.get("type") {
        let accepts = kind == "object"
            || kind
                .as_array()
                .is_some_and(|kinds| kinds.iter().any(|kind| kind == "object"));
        if !accepts {
            return false;
        }
    }
    if let Some(clauses) = object.get("allOf").and_then(Value::as_array)
        && !clauses.iter().all(admits_object)
    {
        return false;
    }
    for keyword in ["anyOf", "oneOf"] {
        if let Some(clauses) = object.get(keyword).and_then(Value::as_array)
            && !clauses.iter().any(admits_object)
        {
            return false;
        }
    }
    true
}
fn validate_definition(schema: &Value) -> Result<(), OutputSchemaError> {
    let object = schema.as_object().ok_or_else(|| invalid("schema"))?;
    if let Some(kind) = object.get("type") {
        let known = |s: &str| {
            matches!(
                s,
                "object" | "array" | "string" | "integer" | "number" | "boolean" | "null"
            )
        };
        let valid = if let Some(kind) = kind.as_str() {
            known(kind)
        } else if let Some(kinds) = kind.as_array() {
            !kinds.is_empty() && kinds.iter().all(|kind| kind.as_str().is_some_and(known))
        } else {
            false
        };
        if !valid {
            return Err(invalid("type"));
        }
    }
    if let Some(properties) = object.get("properties") {
        for schema in properties
            .as_object()
            .ok_or_else(|| invalid("properties"))?
            .values()
        {
            validate_definition(schema)?;
        }
    }
    if let Some(additional) = object.get("additionalProperties")
        && !additional.is_boolean()
    {
        validate_definition(additional)?;
    }
    if let Some(items) = object.get("items") {
        validate_definition(items)?;
    }
    if let Some(required) = object.get("required") {
        let keys = required.as_array().ok_or_else(|| invalid("required"))?;
        if !keys.iter().all(Value::is_string) {
            return Err(invalid("required"));
        }
    }
    for keyword in ["minItems", "maxItems", "minLength", "maxLength"] {
        if object.get(keyword).is_some_and(|v| v.as_u64().is_none()) {
            return Err(invalid(keyword));
        }
    }
    if object.get("uniqueItems").is_some_and(|v| !v.is_boolean()) {
        return Err(invalid("uniqueItems"));
    }
    if let Some(pattern) = object.get("pattern") {
        regex_engine::validate_pattern(pattern.as_str().ok_or_else(|| invalid("pattern"))?)?;
    }
    if object
        .get("enum")
        .is_some_and(|v| v.as_array().is_none_or(Vec::is_empty))
    {
        return Err(invalid("enum"));
    }
    for keyword in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] {
        if object.get(keyword).is_some_and(|v| !v.is_number()) {
            return Err(invalid(keyword));
        }
    }
    if object
        .get("multipleOf")
        .is_some_and(|v| v.as_f64().is_none_or(|n| n <= 0.0))
    {
        return Err(invalid("multipleOf"));
    }
    for keyword in ["anyOf", "oneOf", "allOf"] {
        if let Some(clauses) = object.get(keyword) {
            let clauses = clauses
                .as_array()
                .filter(|v| !v.is_empty())
                .ok_or_else(|| invalid(keyword))?;
            for clause in clauses {
                validate_definition(clause)?;
            }
        }
    }
    Ok(())
}
fn json_equal(left: &Value, right: &Value) -> bool {
    match (left, right) {
        (Value::Number(a), Value::Number(b)) => {
            if a == b {
                return true;
            }
            let float_equals_integer = |float: f64, integer: &serde_json::Number| {
                if !float.is_finite() || float.fract() != 0.0 {
                    return false;
                }
                if let Some(value) = integer.as_i64() {
                    float >= i64::MIN as f64
                        && float < -(i64::MIN as f64)
                        && (float as i64) == value
                } else if let Some(value) = integer.as_u64() {
                    float >= 0.0 && float < (u64::MAX as f64) && (float as u64) == value
                } else {
                    integer.as_f64() == Some(float)
                }
            };
            if a.is_f64() {
                a.as_f64().is_some_and(|f| float_equals_integer(f, b))
            } else if b.is_f64() {
                b.as_f64().is_some_and(|f| float_equals_integer(f, a))
            } else {
                false
            }
        }
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| json_equal(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(key, value)| b.get(key).is_some_and(|other| json_equal(value, other)))
        }
        _ => left == right,
    }
}
fn integer_number(value: &serde_json::Number) -> Option<i128> {
    value
        .as_i64()
        .map(i128::from)
        .or_else(|| value.as_u64().map(i128::from))
}
fn compare_numbers(a: &serde_json::Number, b: &serde_json::Number) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    fn float_integer(float: f64, integer: i128) -> Ordering {
        let whole = float as i128;
        match whole.cmp(&integer) {
            Ordering::Equal => float.fract().partial_cmp(&0.0).unwrap_or(Ordering::Equal),
            ordering => ordering,
        }
    }
    match (integer_number(a), integer_number(b)) {
        (Some(a), Some(b)) => a.cmp(&b),
        (None, Some(b)) => float_integer(a.as_f64().unwrap_or(0.0), b),
        (Some(a), None) => float_integer(b.as_f64().unwrap_or(0.0), a).reverse(),
        (None, None) => a
            .as_f64()
            .partial_cmp(&b.as_f64())
            .unwrap_or(Ordering::Equal),
    }
}
fn decimal_parts(number: &serde_json::Number) -> Option<(u128, i32)> {
    let text = number.to_string();
    let text = text.trim_start_matches('-');
    let (mantissa, exponent) = match text.split_once(['e', 'E']) {
        Some((mantissa, exponent)) => (mantissa, exponent.parse::<i32>().ok()?),
        None => (text, 0),
    };
    let (whole, fractional) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits = format!("{whole}{fractional}");
    Some((
        digits.parse().ok()?,
        exponent - i32::try_from(fractional.len()).ok()?,
    ))
}
fn decimal_multiple(
    value: &serde_json::Number,
    divisor: &serde_json::Number,
) -> Result<bool, OutputSchemaError> {
    let (mut numerator, numerator_exp) = decimal_parts(value).ok_or_else(|| invalid("number"))?;
    let (mut denominator, denominator_exp) =
        decimal_parts(divisor).ok_or_else(|| invalid("multipleOf"))?;
    if denominator == 0 {
        return Err(invalid("multipleOf"));
    }
    if numerator == 0 {
        return Ok(true);
    }
    let (mut a, mut b) = (numerator, denominator);
    while b != 0 {
        (a, b) = (b, a % b);
    }
    numerator /= a;
    denominator /= a;
    let difference = numerator_exp - denominator_exp;
    if difference >= 0 {
        let mut twos = 0;
        let mut fives = 0;
        while denominator % 2 == 0 {
            denominator /= 2;
            twos += 1;
        }
        while denominator % 5 == 0 {
            denominator /= 5;
            fives += 1;
        }
        Ok(denominator == 1 && twos <= difference && fives <= difference)
    } else {
        if denominator != 1 {
            return Ok(false);
        }
        let mut zeros = 0;
        while numerator % 10 == 0 {
            numerator /= 10;
            zeros += 1;
        }
        Ok(zeros >= -difference)
    }
}
fn invalid(keyword: &str) -> OutputSchemaError {
    OutputSchemaError::InvalidSchema(format!("invalid {keyword}"))
}
fn validate(
    schema: &Value,
    value: &Value,
    path: &str,
    options: &ValidatorOptions,
    cache: &mut PatternCache,
) -> Result<bool, OutputSchemaError> {
    let schema = schema.as_object().ok_or_else(|| invalid("schema"))?;
    if let Some(kind) = schema.get("type") {
        let accepts = |kind: &str| match kind {
            "object" => value.is_object(),
            "array" => value.is_array(),
            "string" => value.is_string(),
            "integer" => {
                value.as_i64().is_some()
                    || value.as_u64().is_some()
                    || value.as_f64().is_some_and(|n| n.fract() == 0.0)
            }
            "number" => value.is_number(),
            "boolean" => value.is_boolean(),
            "null" => value.is_null(),
            _ => false,
        };
        let good = if let Some(kind) = kind.as_str() {
            accepts(kind)
        } else if let Some(kinds) = kind.as_array() {
            kinds.iter().any(|v| v.as_str().is_some_and(accepts))
        } else {
            return Err(invalid("type"));
        };
        if !good {
            return Ok(false);
        }
    }
    if schema.get("const").is_some_and(|v| !json_equal(v, value)) {
        return Ok(false);
    }
    if let Some(choices) = schema.get("enum")
        && !choices
            .as_array()
            .ok_or_else(|| invalid("enum"))?
            .iter()
            .any(|choice| json_equal(choice, value))
    {
        return Ok(false);
    }
    if let Some(object) = value.as_object() {
        if let Some(required) = schema.get("required") {
            for key in required.as_array().ok_or_else(|| invalid("required"))? {
                if !object.contains_key(key.as_str().ok_or_else(|| invalid("required"))?) {
                    return Ok(false);
                }
            }
        }
        let props = schema
            .get("properties")
            .map(|p| p.as_object().ok_or_else(|| invalid("properties")))
            .transpose()?;
        for (key, entry) in object {
            let child = props.and_then(|p| p.get(key));
            let additional = schema.get("additionalProperties");
            match child.or(additional) {
                Some(Value::Bool(false)) if child.is_none() => return Ok(false),
                Some(Value::Bool(true)) if child.is_none() => {}
                Some(child_schema)
                    if !validate(
                        child_schema,
                        entry,
                        &format!("{path}.{key}"),
                        options,
                        cache,
                    )? =>
                {
                    return Ok(false);
                }
                Some(_) => {}
                None => {}
            }
        }
    }
    if let Some(array) = value.as_array() {
        for (name, lower) in [("minItems", true), ("maxItems", false)] {
            if let Some(bound) = schema.get(name) {
                let n = bound.as_u64().ok_or_else(|| invalid(name))?;
                if (lower && (array.len() as u64) < n) || (!lower && (array.len() as u64) > n) {
                    return Ok(false);
                }
            }
        }
        if schema.get("uniqueItems").and_then(Value::as_bool) == Some(true) {
            for (i, item) in array.iter().enumerate() {
                if array[..i].iter().any(|previous| json_equal(previous, item)) {
                    return Ok(false);
                }
            }
        }
        if let Some(items) = schema.get("items") {
            for (i, item) in array.iter().enumerate() {
                if !validate(items, item, &format!("{path}[{i}]"), options, cache)? {
                    return Ok(false);
                }
            }
        }
    }
    if let Some(text) = value.as_str() {
        for (name, lower) in [("minLength", true), ("maxLength", false)] {
            if let Some(bound) = schema.get(name) {
                let n = bound.as_u64().ok_or_else(|| invalid(name))?;
                let len = grapheme::count(text) as u64;
                if (lower && len < n) || (!lower && len > n) {
                    return Ok(false);
                }
            }
        }
        if let Some(pattern) = schema.get("pattern") {
            let pattern = pattern.as_str().ok_or_else(|| invalid("pattern"))?;
            if !regex_engine::matches_cached(cache, pattern, text, path, options)? {
                return Ok(false);
            }
        }
    }
    if let Some(number) = value.as_number() {
        use std::cmp::Ordering;
        for (name, mode) in [
            ("minimum", 0),
            ("maximum", 1),
            ("exclusiveMinimum", 2),
            ("exclusiveMaximum", 3),
        ] {
            if let Some(bound) = schema.get(name) {
                let bound = bound.as_number().ok_or_else(|| invalid(name))?;
                let ordering = compare_numbers(number, bound);
                if match mode {
                    0 => ordering == Ordering::Less,
                    1 => ordering == Ordering::Greater,
                    2 => ordering != Ordering::Greater,
                    _ => ordering != Ordering::Less,
                } {
                    return Ok(false);
                }
            }
        }
        if let Some(divisor) = schema.get("multipleOf") {
            let divisor = divisor.as_number().ok_or_else(|| invalid("multipleOf"))?;
            if !decimal_multiple(number, divisor)? {
                return Ok(false);
            }
        }
    }
    for (name, mode) in [("anyOf", 0), ("oneOf", 1), ("allOf", 2)] {
        if let Some(clauses) = schema.get(name) {
            let clauses = clauses.as_array().ok_or_else(|| invalid(name))?;
            let mut count = 0;
            for clause in clauses {
                if validate(clause, value, path, options, cache)? {
                    count += 1;
                }
            }
            if match mode {
                0 => count == 0,
                1 => count != 1,
                _ => count != clauses.len(),
            } {
                return Ok(false);
            }
        }
    }
    Ok(true)
}
