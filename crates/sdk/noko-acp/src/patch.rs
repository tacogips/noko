//! Three-state updates for optional protocol fields.

use serde::{Deserialize, Deserializer, Serialize, Serializer, de::DeserializeOwned};
use serde_json::{Map, Value};

/// A field that is unchanged, cleared, or replaced.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Patch<T> {
    #[default]
    Unchanged,
    Clear,
    Set(T),
}

impl<T> Patch<T> {
    /// Used with `#[serde(skip_serializing_if = "Patch::is_unchanged")]`.
    #[must_use]
    pub const fn is_unchanged(&self) -> bool {
        matches!(self, Self::Unchanged)
    }
}

impl<T: Serialize> Serialize for Patch<T> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Unchanged | Self::Clear => serializer.serialize_none(),
            Self::Set(value) => value.serialize(serializer),
        }
    }
}

impl<'de, T: DeserializeOwned> Deserialize<'de> for Patch<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        if value.is_null() {
            Ok(Self::Clear)
        } else {
            Ok(serde_json::from_value(value).map_or(Self::Unchanged, Self::Set))
        }
    }
}

/// Applies a top-level metadata patch; null entries delete their keys.
pub fn apply_metadata(current: &mut Map<String, Value>, patch: Patch<Value>) {
    match patch {
        Patch::Unchanged => {}
        Patch::Clear => current.clear(),
        Patch::Set(Value::Object(entries)) => {
            for (key, value) in entries {
                if value.is_null() {
                    current.remove(&key);
                } else {
                    current.insert(key, value);
                }
            }
        }
        Patch::Set(_) => {}
    }
}

#[cfg(test)]
mod tests {
    use super::{Patch, apply_metadata};
    use serde::{Deserialize, Serialize};
    use serde_json::{Value, json};

    #[derive(Debug, Deserialize, Serialize, PartialEq)]
    struct Update {
        #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
        field: Patch<String>,
    }

    #[test]
    fn field_round_trip_and_lenient_decode() {
        for (input, expected) in [
            (json!({}), Patch::Unchanged),
            (json!({"field": null}), Patch::Clear),
            (json!({"field": "text"}), Patch::Set("text".to_owned())),
            (json!({"field": 42}), Patch::Unchanged),
        ] {
            let update: Update = serde_json::from_value(input).unwrap();
            assert_eq!(update.field, expected);
        }
        assert_eq!(
            serde_json::to_value(Update {
                field: Patch::Unchanged
            })
            .unwrap(),
            json!({})
        );
        assert_eq!(
            serde_json::to_value(Update {
                field: Patch::Clear
            })
            .unwrap(),
            json!({"field": null})
        );
        assert_eq!(
            serde_json::to_value(Update {
                field: Patch::Set("text".into())
            })
            .unwrap(),
            json!({"field": "text"})
        );
    }

    #[test]
    fn metadata_patch_preserves_deletes_replaces_and_clears() {
        let mut current = json!({"keep": 1, "delete": 2, "replace": 3})
            .as_object()
            .unwrap()
            .clone();
        let original = current.clone();
        apply_metadata(&mut current, Patch::Unchanged);
        assert_eq!(current, original);
        apply_metadata(
            &mut current,
            Patch::Set(json!({"delete": null, "replace": 4, "new": 5})),
        );
        assert_eq!(
            Value::Object(current.clone()),
            json!({"keep": 1, "replace": 4, "new": 5})
        );
        apply_metadata(&mut current, Patch::Clear);
        assert!(current.is_empty());
    }
}
