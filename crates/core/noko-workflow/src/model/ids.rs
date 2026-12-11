//! Validated identifiers used by workflow models.

use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use std::{fmt, str::FromStr};
use thiserror::Error;

/// Invalid workflow identifier.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
#[error("invalid {kind}: {value}")]
pub struct IdentifierError {
    pub kind: &'static str,
    pub value: String,
}

fn valid_component(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && !value.contains("..")
        && value
            .bytes()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric())
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'-'))
}

macro_rules! identifier {
    ($name:ident, $label:literal) => {
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(String);
        impl $name {
            /// Construct a validated identifier.
            pub fn new(value: impl Into<String>) -> Result<Self, IdentifierError> {
                let value = value.into();
                if valid_component(&value)
                    || ($label == "transition label"
                        && super::branch_label::evaluate_branch_label(
                            &value,
                            &serde_json::Map::new(),
                            &serde_json::Value::Null,
                        )
                        .is_some())
                {
                    Ok(Self(value))
                } else {
                    Err(IdentifierError {
                        kind: $label,
                        value,
                    })
                }
            }
            /// Borrow the identifier string.
            #[must_use]
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }
        impl FromStr for $name {
            type Err = IdentifierError;
            fn from_str(s: &str) -> Result<Self, Self::Err> {
                Self::new(s)
            }
        }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(&self.0)
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                Self::new(String::deserialize(deserializer)?).map_err(de::Error::custom)
            }
        }
    };
}

identifier!(WorkflowId, "workflow id");
identifier!(NodeId, "node id");
identifier!(StepId, "step id");
identifier!(TransitionLabel, "transition label");

/// Canonical plugin action identifier.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PluginId(String);
impl PluginId {
    /// Validate and normalize recognized legacy built-in namespaces.
    pub fn new(value: impl Into<String>) -> Result<Self, IdentifierError> {
        let value = value.into();
        let normalized = value
            .strip_prefix("vemna/")
            .or_else(|| value.strip_prefix("riela/"))
            .map_or_else(|| value.clone(), |name| format!("noko/{name}"));
        let valid = if let Some((package, action)) = normalized.split_once('/') {
            valid_component(package)
                && valid_component(action)
                && !action.starts_with("noko-apple-")
        } else {
            valid_component(&normalized) && !normalized.starts_with("noko-apple-")
        };
        if valid {
            Ok(Self(normalized))
        } else {
            Err(IdentifierError {
                kind: "plugin id",
                value,
            })
        }
    }
    /// Borrow the canonical name.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
impl fmt::Display for PluginId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
impl FromStr for PluginId {
    type Err = IdentifierError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::new(s)
    }
}
impl Serialize for PluginId {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.0)
    }
}
impl<'de> Deserialize<'de> for PluginId {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Self::new(String::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ids_validate_and_plugin_aliases_serialize_canonically() {
        assert!(StepId::new(" ").is_err());
        assert!(StepId::new("a/../b").is_err());
        let id: PluginId = serde_json::from_str("\"vemna/git-commit\"").unwrap();
        assert_eq!(serde_json::to_string(&id).unwrap(), "\"noko/git-commit\"");
        // Namespaced ids are grammatical; availability is decided by binding.
        assert!(PluginId::new("kaiba/action").is_ok());
        assert!(PluginId::new("kaiba/a/b").is_err());
        assert!(PluginId::new("noko-apple-calendar").is_err());
    }
}
