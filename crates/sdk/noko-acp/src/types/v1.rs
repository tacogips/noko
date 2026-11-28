//! ACP v1 wire types.
use super::shared::{ContentBlock, Implementation, StopReason};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InitializeRequest {
    pub protocol_version: u16,
    #[serde(default)]
    pub client_capabilities: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_info: Option<Implementation>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InitializeResponse {
    pub protocol_version: u16,
    #[serde(default)]
    pub agent_capabilities: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_info: Option<Implementation>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewSessionRequest {
    pub cwd: String,
    #[serde(default)]
    pub mcp_servers: Vec<Value>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewSessionResponse {
    pub session_id: String,
    #[serde(flatten)]
    pub extra_fields: std::collections::BTreeMap<String, Value>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptRequest {
    pub session_id: String,
    pub prompt: Vec<ContentBlock>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptResponse {
    pub stop_reason: StopReason,
}
update_union!(SessionUpdate {
    UserMessageChunk => "user_message_chunk", AgentMessageChunk => "agent_message_chunk",
    AgentThoughtChunk => "agent_thought_chunk", ToolCall => "tool_call",
    ToolCallUpdate => "tool_call_update", Plan => "plan"
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionNotification {
    pub session_id: String,
    pub update: SessionUpdate,
}

/// A file read requested by an agent from its client.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadTextFileRequest {
    pub session_id: String,
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadTextFileResponse {
    pub content: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WriteTextFileRequest {
    pub session_id: String,
    pub path: String,
    pub content: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetModelRequest {
    pub session_id: String,
    pub model_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetConfigOptionRequest {
    pub session_id: String,
    pub config_id: String,
    pub value: String,
}

/// Open tool-call content union; future variants retain their complete JSON.
#[derive(Clone, Debug, PartialEq)]
pub enum ToolCallContent {
    Content(Value),
    Diff(Value),
    Terminal(Value),
    Other(Value),
}

impl Serialize for ToolCallContent {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::Error as _;
        let (tag, mut value) = match self {
            Self::Content(value) => (Some("content"), value.clone()),
            Self::Diff(value) => (Some("diff"), value.clone()),
            Self::Terminal(value) => (Some("terminal"), value.clone()),
            Self::Other(value) => (None, value.clone()),
        };
        if let Some(tag) = tag {
            value
                .as_object_mut()
                .ok_or_else(|| S::Error::custom("union value must be an object"))?
                .insert("type".into(), Value::String(tag.into()));
        }
        value.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for ToolCallContent {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        Ok(match value.get("type").and_then(Value::as_str) {
            Some("content") => Self::Content(value),
            Some("diff") => Self::Diff(value),
            Some("terminal") => Self::Terminal(value),
            _ => Self::Other(value),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::SessionUpdate;
    use serde_json::json;
    #[test]
    fn session_update_preserves_unknown() {
        let value = json!({"sessionUpdate":"future_update", "data":42});
        let update: SessionUpdate = serde_json::from_value(value.clone()).unwrap();
        assert!(matches!(update, SessionUpdate::Other(_)));
        assert_eq!(serde_json::to_value(update).unwrap(), value);
    }
}
