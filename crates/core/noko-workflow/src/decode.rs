//! Format decoding into shared JSON-compatible values.

use serde_json::Value;
use thiserror::Error;

pub use crate::json_decode::decode_authored_json;
pub use crate::yaml_decode::{YamlError, decode_authored_yaml};

/// Format decoding failed.
#[derive(Debug, Error)]
pub enum DecodeError {
    #[error("invalid TOML: {0}")]
    Toml(#[from] toml::de::Error),
    #[error("TOML datetime values are not supported at {0}")]
    DateTime(String),
    #[error("non-finite TOML number at {0}")]
    NonFinite(String),
    #[error("value is not representable as JSON: {0}")]
    Json(#[from] serde_json::Error),
}

fn reject_datetime(value: &toml::Value, path: &str) -> Result<(), DecodeError> {
    match value {
        toml::Value::Datetime(_) => Err(DecodeError::DateTime(path.to_owned())),
        toml::Value::Float(value) if !value.is_finite() => {
            Err(DecodeError::NonFinite(path.to_owned()))
        }
        toml::Value::Array(values) => {
            for (index, value) in values.iter().enumerate() {
                reject_datetime(value, &format!("{path}/{index}"))?;
            }
            Ok(())
        }
        toml::Value::Table(values) => {
            for (key, value) in values {
                let escaped = key.replace('~', "~0").replace('/', "~1");
                reject_datetime(value, &format!("{path}/{escaped}"))?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

/// Decode TOML without treating date and time scalars as strings.
pub fn decode_authored_toml(input: &str) -> Result<Value, DecodeError> {
    let value: toml::Value = toml::from_str(input)?;
    reject_datetime(&value, "")?;
    Ok(serde_json::to_value(value)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn toml_values_and_datetime_rejection() {
        assert_eq!(
            decode_authored_toml("id = 'example'\ncount = 3\n").unwrap(),
            json!({"id": "example", "count": 3})
        );
        assert!(
            matches!(decode_authored_toml("[node]\nwhen = 2026-01-01\n"), Err(DecodeError::DateTime(path)) if path == "/node/when")
        );
        assert!(
            matches!(decode_authored_toml("value = nan"), Err(DecodeError::NonFinite(path)) if path == "/value")
        );
    }
}
