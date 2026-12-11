#![forbid(unsafe_code)]

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// A user-defined map whose keys retain their original spelling.
pub type UserMap = BTreeMap<String, Value>;

/// Common user-defined maps.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct UserMaps {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: UserMap,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub variables: UserMap,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub properties: UserMap,
}

/// One address or an array of addresses, both supported by the provider.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum Recipients {
    One(String),
    Many(Vec<String>),
}

/// Send-email payload. Unknown provider fields are retained.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct SendEmail {
    pub from: String,
    pub to: Recipients,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subject: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub html: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cc: Option<Recipients>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bcc: Option<Recipients>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<Recipients>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: UserMap,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub variables: UserMap,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

/// Batch email send payload.
pub type BatchSend = Vec<SendEmail>;

/// Broadcast creation, update, and send payload fields.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct Broadcast {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subject: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub headers: Option<UserMap>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variables: Option<UserMap>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

/// Contact creation and update payload fields.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct Contact {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub properties: Option<UserMap>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

/// Contact property creation and update payload fields.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct ContactProperty {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

/// Automation creation and update payload fields.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
pub struct Automation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config: Option<UserMap>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

/// Identifier returned by resource creation endpoints.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub struct CreatedResource {
    pub id: String,
}

/// Provider payload retained without normalization for verbatim output.
pub type RawResponse = Box<serde_json::value::RawValue>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mixed_case_keys_and_unknown_fields_round_trip() {
        let input = r#"{"headers":{"X-Custom-Key":"value"},"variables":{"MixedCase":1},"properties":{"AnotherKey":true}}"#;
        let parsed: UserMaps = serde_json::from_str(input).unwrap();
        let output = serde_json::to_value(parsed).unwrap();
        assert_eq!(output["headers"]["X-Custom-Key"], "value");
        assert_eq!(output["variables"]["MixedCase"], 1);
        assert_eq!(output["properties"]["AnotherKey"], true);
        let email: SendEmail = serde_json::from_str(r#"{"from":"a@example.invalid","to":"b@example.invalid","subject":"Hi","futureField":true}"#).unwrap();
        assert_eq!(email.extra["futureField"], true);
    }
}
