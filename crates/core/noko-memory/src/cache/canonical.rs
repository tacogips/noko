//! Foundation-compatible cache identity and JSON encoding.
use super::CacheError;
use serde_json::Value;

pub(super) fn nfc(value: &str) -> String {
    icu_normalizer::ComposingNormalizer::new_nfc()
        .normalize(value)
        .into_owned()
}

pub(super) fn swift_json(value: &Value) -> Result<String, CacheError> {
    fn write(value: &Value, out: &mut String) -> Result<(), CacheError> {
        match value {
            Value::Null => out.push_str("null"),
            Value::Bool(value) => out.push_str(if *value { "true" } else { "false" }),
            Value::Number(number) if number.is_f64() => {
                let value = number.as_f64().ok_or(CacheError::Invalid("number"))?;
                let magnitude = value.abs();
                if magnitude != 0.0 && !(0.0001..=9_007_199_254_740_992.0).contains(&magnitude) {
                    let rendered = format!("{value:e}");
                    let (mantissa, exponent) = rendered
                        .split_once('e')
                        .ok_or(CacheError::Invalid("number"))?;
                    let exponent: i32 = exponent
                        .parse()
                        .map_err(|_| CacheError::Invalid("number"))?;
                    out.push_str(mantissa);
                    out.push_str(&format!("e{exponent:+03}"));
                } else {
                    out.push_str(&value.to_string());
                }
            }
            Value::Number(number) => out.push_str(&number.to_string()),
            Value::String(value) => out.push_str(&serde_json::to_string(value)?),
            Value::Array(values) => {
                out.push('[');
                for (index, value) in values.iter().enumerate() {
                    if index != 0 {
                        out.push(',');
                    }
                    write(value, out)?;
                }
                out.push(']');
            }
            Value::Object(values) => {
                out.push('{');
                let mut entries: Vec<_> = values.iter().collect();
                entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                for (index, (key, value)) in entries.into_iter().enumerate() {
                    if index != 0 {
                        out.push(',');
                    }
                    out.push_str(&serde_json::to_string(key)?);
                    out.push(':');
                    write(value, out)?;
                }
                out.push('}');
            }
        }
        Ok(())
    }
    let mut out = String::new();
    write(value, &mut out)?;
    Ok(out)
}
