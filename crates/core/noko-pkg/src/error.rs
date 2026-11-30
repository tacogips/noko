//! Typed manifest decoding errors shared by the package formats.

use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::fmt;

/// A strict manifest schema violation.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum DecodeError {
    #[error("unsupported key {key:?} at {path}")]
    UnsupportedKey { path: String, key: String },
    #[error("{0}")]
    Invalid(String),
}

pub(crate) fn object_keys(value: &Value, path: &str, allowed: &[&str]) -> Result<(), DecodeError> {
    if let Some(map) = value.as_object()
        && let Some(key) = map.keys().find(|key| !allowed.contains(&key.as_str()))
    {
        return Err(DecodeError::UnsupportedKey {
            path: path.into(),
            key: key.clone(),
        });
    }
    Ok(())
}

pub(crate) fn elements(
    value: &Value,
    field: &str,
    parent: &str,
    mut check: impl FnMut(&Value, &str) -> Result<(), DecodeError>,
) -> Result<(), DecodeError> {
    if let Some(items) = value.get(field).and_then(Value::as_array) {
        for (index, item) in items.iter().enumerate() {
            check(item, &format!("{parent}/{field}/{index}"))?;
        }
    }
    Ok(())
}

/// Keep JSON map members unique before typed decoding. In particular, dynamic
/// capability maps cannot collapse duplicate entries into one authorization.
struct UniqueValue(Value);

impl<'de> Deserialize<'de> for UniqueValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct UniqueVisitor;
        impl<'de> Visitor<'de> for UniqueVisitor {
            type Value = UniqueValue;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("JSON without duplicate object keys")
            }

            fn visit_bool<E>(self, value: bool) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Bool(value)))
            }

            fn visit_i64<E>(self, value: i64) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::from(value)))
            }

            fn visit_u64<E>(self, value: u64) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::from(value)))
            }

            fn visit_f64<E>(self, value: f64) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::from(value)))
            }

            fn visit_str<E>(self, value: &str) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::String(value.into())))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Null))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut access: A) -> Result<Self::Value, A::Error> {
                let mut values = Vec::new();
                while let Some(UniqueValue(value)) = access.next_element()? {
                    values.push(value);
                }
                Ok(UniqueValue(Value::Array(values)))
            }

            fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<Self::Value, A::Error> {
                let mut values = Map::new();
                while let Some((key, UniqueValue(value))) = access.next_entry::<String, _>()? {
                    if values.contains_key(&key) {
                        return Err(de::Error::custom(format!("duplicate object key {key:?}")));
                    }
                    values.insert(key, value);
                }
                Ok(UniqueValue(Value::Object(values)))
            }
        }
        deserializer.deserialize_any(UniqueVisitor)
    }
}

pub(crate) fn strict_json(bytes: &[u8]) -> Result<Value, DecodeError> {
    serde_json::from_slice::<UniqueValue>(bytes)
        .map(|UniqueValue(value)| value)
        .map_err(|error| DecodeError::Invalid(error.to_string()))
}
