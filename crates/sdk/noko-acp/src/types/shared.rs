//! Types shared by the two ACP protocol versions.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;

use crate::wire::{AcpError, ErrorCode, RequestId};

macro_rules! open_enum {
    ($name:ident { $($variant:ident => $wire:literal),+ $(,)? }) => {
        #[derive(Clone, Debug, PartialEq, Eq)]
        pub enum $name { $($variant,)+ Other(String) }
        impl $name {
            #[must_use]
            pub fn as_str(&self) -> &str {
                match self { $(Self::$variant => $wire,)+ Self::Other(value) => value }
            }
        }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = String::deserialize(deserializer)?;
                Ok(match value.as_str() { $($wire => Self::$variant,)+ _ => Self::Other(value) })
            }
        }
    };
}

open_enum!(ToolKind { Read => "read", Edit => "edit", Delete => "delete", Move => "move", Search => "search", Execute => "execute", Think => "think", Fetch => "fetch", SwitchMode => "switch_mode" });
open_enum!(ToolCallStatus { Pending => "pending", InProgress => "in_progress", Paused => "paused", Completed => "completed", Failed => "failed", Cancelled => "cancelled" });
open_enum!(V2SessionState { Idle => "idle", Running => "running", RequiresAction => "requires_action" });
open_enum!(StopReason { EndTurn => "end_turn", MaxTokens => "max_tokens", MaxTurnRequests => "max_turn_requests", Refusal => "refusal", Cancelled => "cancelled", Error => "error" });
open_enum!(PlanPriority { High => "high", Medium => "medium", Low => "low" });
open_enum!(PlanStatus { Pending => "pending", InProgress => "in_progress", Completed => "completed" });
open_enum!(PermissionOptionKind { AllowOnce => "allow_once", AllowAlways => "allow_always", RejectOnce => "reject_once", RejectAlways => "reject_always" });
open_enum!(DiffOperation { Add => "add", Modify => "modify", Delete => "delete" });
open_enum!(NoticeSeverity { Info => "info", Warning => "warning", Error => "error" });

impl ToolCallStatus {
    /// Rank used to prevent regressions. Unknown states are treated as open.
    #[must_use]
    pub const fn rank(&self) -> u8 {
        match self {
            Self::Pending | Self::Other(_) => 0,
            Self::InProgress | Self::Paused => 1,
            Self::Completed | Self::Failed | Self::Cancelled => 2,
        }
    }
}

/// Keep terminal statuses and reject regressions.
#[must_use]
pub fn advance_tool_call(current: ToolCallStatus, next: ToolCallStatus) -> ToolCallStatus {
    if current.rank() == 2 || next.rank() < current.rank() {
        current
    } else {
        next
    }
}

/// Settle every open call at a turn boundary.
pub fn settle_open_tool_calls(calls: &mut [ToolCallStatus], success: bool) {
    for call in calls {
        if call.rank() < 2 {
            *call = if success {
                ToolCallStatus::Completed
            } else {
                ToolCallStatus::Failed
            };
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Implementation {
    pub name: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnvVariable {
    pub name: String,
    pub value: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionOption {
    pub option_id: String,
    pub name: String,
    pub kind: PermissionOptionKind,
}

/// The result of a permission request, including unknown future outcomes.
#[derive(Clone, Debug, PartialEq)]
pub enum PermissionOutcome {
    Cancelled,
    Selected { option_id: String },
    Other(Value),
}
impl Serialize for PermissionOutcome {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Cancelled => serde_json::json!({"outcome":"cancelled"}).serialize(serializer),
            Self::Selected { option_id } => {
                serde_json::json!({"outcome":"selected", "optionId":option_id})
                    .serialize(serializer)
            }
            Self::Other(value) => value.serialize(serializer),
        }
    }
}
impl<'de> Deserialize<'de> for PermissionOutcome {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        Ok(match value.get("outcome").and_then(Value::as_str) {
            Some("cancelled") => Self::Cancelled,
            Some("selected") => match value.get("optionId").and_then(Value::as_str) {
                Some(id) => Self::Selected {
                    option_id: id.to_owned(),
                },
                None => Self::Other(value),
            },
            _ => Self::Other(value),
        })
    }
}

/// Accept only a selected option offered with a known kind.
#[must_use]
pub fn validate_permission_choice(
    offered: &[PermissionOption],
    outcome: PermissionOutcome,
) -> PermissionOutcome {
    if let PermissionOutcome::Selected { ref option_id } = outcome
        && offered.iter().any(|option| {
            option.option_id == *option_id && !matches!(option.kind, PermissionOptionKind::Other(_))
        })
    {
        return outcome;
    }
    PermissionOutcome::Cancelled
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RequestPermissionResponse {
    pub outcome: PermissionOutcome,
}
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SupportMarker {}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionRequest {
    pub session_id: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CancelNotification {
    pub request_id: RequestId,
}
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListSessionsRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListSessionsResponse {
    pub sessions: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

/// Encode a nonzero session-list offset.
pub fn encode_list_cursor(offset: usize) -> Result<String, AcpError> {
    if offset == 0 {
        return Err(invalid_cursor());
    }
    Ok(STANDARD.encode(format!("offset:{offset}")))
}
/// Decode a strict standard-base64 nonzero session-list offset.
pub fn decode_list_cursor(cursor: &str) -> Result<usize, AcpError> {
    if cursor.contains(['\r', '\n']) {
        return Err(invalid_cursor());
    }
    let decoded = STANDARD.decode(cursor).map_err(|_| invalid_cursor())?;
    let value = std::str::from_utf8(&decoded).map_err(|_| invalid_cursor())?;
    let digits = value.strip_prefix("offset:").ok_or_else(invalid_cursor)?;
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return Err(invalid_cursor());
    }
    let offset: usize = digits.parse().map_err(|_| invalid_cursor())?;
    if offset == 0 {
        return Err(invalid_cursor());
    }
    Ok(offset)
}
fn invalid_cursor() -> AcpError {
    AcpError::new(ErrorCode::InvalidParams, "invalid session cursor")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn open_enum_and_tool_transitions() {
        let unknown: ToolCallStatus = serde_json::from_str("\"new_status\"").unwrap();
        assert_eq!(serde_json::to_string(&unknown).unwrap(), "\"new_status\"");
        assert_eq!(
            advance_tool_call(ToolCallStatus::Completed, ToolCallStatus::Pending),
            ToolCallStatus::Completed
        );
        let mut calls = [
            unknown,
            ToolCallStatus::InProgress,
            ToolCallStatus::Cancelled,
        ];
        settle_open_tool_calls(&mut calls, false);
        assert_eq!(
            calls,
            [
                ToolCallStatus::Failed,
                ToolCallStatus::Failed,
                ToolCallStatus::Cancelled
            ]
        );
    }
    #[test]
    fn cursor_and_permission_fail_closed() {
        let cursor = encode_list_cursor(50).unwrap();
        assert_eq!(decode_list_cursor(&cursor).unwrap(), 50);
        assert!(decode_list_cursor(&(cursor + "\n")).is_err());
        assert!(encode_list_cursor(0).is_err());
        let offered = [PermissionOption {
            option_id: "x".into(),
            name: "x".into(),
            kind: PermissionOptionKind::Other("future".into()),
        }];
        assert_eq!(
            validate_permission_choice(
                &offered,
                PermissionOutcome::Selected {
                    option_id: "x".into()
                }
            ),
            PermissionOutcome::Cancelled
        );
    }
}

/// A content block with forward-compatible preservation of unknown variants.
#[derive(Clone, Debug, PartialEq)]
pub enum ContentBlock {
    Text(Value),
    Image(Value),
    Audio(Value),
    ResourceLink(Value),
    Resource(Value),
    Other(Value),
}
impl Serialize for ContentBlock {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Text(v)
            | Self::Image(v)
            | Self::Audio(v)
            | Self::ResourceLink(v)
            | Self::Resource(v)
            | Self::Other(v) => v.serialize(serializer),
        }
    }
}
impl<'de> Deserialize<'de> for ContentBlock {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        Ok(match value.get("type").and_then(Value::as_str) {
            Some("text") => Self::Text(value),
            Some("image") => Self::Image(value),
            Some("audio") => Self::Audio(value),
            Some("resource_link") => Self::ResourceLink(value),
            Some("resource") => Self::Resource(value),
            _ => Self::Other(value),
        })
    }
}

/// A system prompt value kept separate from its enclosing request.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct SystemPrompt(pub Value);

/// Shared configuration option with explicit v1 and v2 wire encoders.
#[derive(Clone, Debug, PartialEq)]
pub struct SessionConfigOption {
    pub id: String,
    pub group: Option<String>,
    pub extra_fields: serde_json::Map<String, Value>,
}
impl SessionConfigOption {
    #[must_use]
    pub fn to_v1_value(&self) -> Value {
        self.to_value(false)
    }
    #[must_use]
    pub fn to_v2_value(&self) -> Value {
        self.to_value(true)
    }
    fn to_value(&self, v2: bool) -> Value {
        let mut fields = self.extra_fields.clone();
        for key in ["id", "configId", "group", "groupId"] {
            fields.remove(key);
        }
        fields.insert(
            if v2 { "configId" } else { "id" }.into(),
            Value::String(self.id.clone()),
        );
        if let Some(group) = &self.group {
            fields.insert(
                if v2 { "groupId" } else { "group" }.into(),
                Value::String(group.clone()),
            );
        }
        Value::Object(fields)
    }
}
impl Serialize for SessionConfigOption {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.to_v1_value().serialize(serializer)
    }
}
impl<'de> Deserialize<'de> for SessionConfigOption {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let mut fields = serde_json::Map::<String, Value>::deserialize(deserializer)?;
        let id = fields
            .remove("configId")
            .or_else(|| fields.remove("id"))
            .and_then(|value| value.as_str().map(str::to_owned))
            .ok_or_else(|| D::Error::custom("missing config option id"))?;
        let group = fields
            .remove("groupId")
            .or_else(|| fields.remove("group"))
            .and_then(|value| value.as_str().map(str::to_owned));
        fields.remove("id");
        fields.remove("configId");
        fields.remove("group");
        fields.remove("groupId");
        Ok(Self {
            id,
            group,
            extra_fields: fields,
        })
    }
}
