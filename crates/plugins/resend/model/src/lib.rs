#![forbid(unsafe_code)]

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// User-defined fields are passed to Resend without altering their keys.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct UserMaps {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub variables: BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub properties: BTreeMap<String, Value>,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mixed_case_keys_round_trip_verbatim() {
        let input = r#"{"headers":{"X-Custom-Key":"value"},"variables":{"MixedCase":1},"properties":{"AnotherKey":true}}"#;
        let parsed: UserMaps = serde_json::from_str(input).unwrap();
        let output = serde_json::to_value(parsed).unwrap();
        assert_eq!(output["headers"]["X-Custom-Key"], "value");
        assert_eq!(output["variables"]["MixedCase"], 1);
        assert_eq!(output["properties"]["AnotherKey"], true);
    }
}

/// Send-email payload. User-defined map keys are serialized verbatim.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct SendEmail {
    pub from: String,
    pub to: Vec<String>,
    pub subject: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub html: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, Value>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub variables: BTreeMap<String, Value>,
}

/// Identifier returned by resource creation endpoints.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub struct CreatedResource {
    pub id: String,
}

/// Provider payload retained without normalization for verbatim output.
pub type RawResponse = Box<serde_json::value::RawValue>;
