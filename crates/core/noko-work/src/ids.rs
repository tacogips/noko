//! Validated identifiers for work records.
use serde::{Deserialize, Deserializer, Serialize};
use std::fmt;

/// Error returned for an empty identifier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("work identifier must not be empty")]
pub struct EmptyId;

macro_rules! identifier {
    ($name:ident) => {
        #[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize)]
        #[serde(transparent)]
        pub struct $name(String);
        impl $name {
            /// Validate an imported or newly generated identifier.
            pub fn new(value: impl Into<String>) -> Result<Self, EmptyId> {
                let value = value.into();
                if value.is_empty() {
                    Err(EmptyId)
                } else {
                    Ok(Self(value))
                }
            }
            /// Return the identifier as a string.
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
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = String::deserialize(deserializer)?;
                Self::new(value).map_err(serde::de::Error::custom)
            }
        }
    };
}
identifier!(IntentId);
identifier!(TaskId);
identifier!(AttemptId);
identifier!(DecisionId);
identifier!(EvidenceId);
identifier!(HandoverId);

/// Injected source of identifiers; callers select the appropriate prefix.
pub trait IdGenerator: Send + Sync {
    fn generate(&self, prefix: &str) -> String;
}

/// Generate an unpredictable suffix for locally created work records.
#[must_use]
pub fn new_local_suffix() -> String {
    uuid::Uuid::new_v4().to_string()
}
