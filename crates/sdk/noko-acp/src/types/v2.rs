//! ACP v2 preview wire types.
use super::shared::{ContentBlock, Implementation, StopReason, V2SessionState};
use crate::patch::Patch;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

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
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub mcp_servers: Vec<Value>,
    #[serde(flatten)]
    pub extra_fields: BTreeMap<String, Value>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewSessionResponse {
    pub session_id: String,
    #[serde(flatten)]
    pub extra_fields: BTreeMap<String, Value>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptRequest {
    pub session_id: String,
    pub prompt: Vec<ContentBlock>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idempotency_key: Option<String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PromptResponse {
    pub message_id: String,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2StateUpdate {
    pub state: V2SessionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stop_reason: Option<StopReason>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<Value>,
    #[serde(flatten)]
    pub extra_fields: BTreeMap<String, Value>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2Message {
    pub message_id: String,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub content: Patch<Vec<ContentBlock>>,
    #[serde(rename = "_meta", default, skip_serializing_if = "Patch::is_unchanged")]
    pub meta: Patch<Value>,
}
update_union!(V2SessionUpdate {
    UserMessageChunk => "user_message_chunk", UserMessage => "user_message",
    AgentMessageChunk => "agent_message_chunk", AgentMessage => "agent_message",
    AgentThoughtChunk => "agent_thought_chunk", AgentThought => "agent_thought",
    StateUpdate => "state_update", ToolCallUpdate => "tool_call_update",
    ToolCallContentChunk => "tool_call_content_chunk", TerminalUpdate => "terminal_update",
    TerminalOutputChunk => "terminal_output_chunk", PlanUpdate => "plan_update",
    PlanRemoved => "plan_removed", AvailableCommandsUpdate => "available_commands_update",
    ConfigOptionUpdate => "config_option_update", SessionInfoUpdate => "session_info_update",
    UsageUpdate => "usage_update", Notice => "notice", ReplayComplete => "replay_complete",
    SubagentUpdate => "subagent_update"
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2SessionNotification {
    pub session_id: String,
    pub update: V2SessionUpdate,
}

// Each union retains the complete payload, including extensions and unknown variants.
macro_rules! open_tagged_union {
    ($name:ident { $($variant:ident => $tag:literal),+ $(,)? }) => {
        #[derive(Clone, Debug, PartialEq)]
        pub enum $name { $($variant(Value),)+ Other(Value) }
        impl Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                use serde::ser::Error as _;
                let (tag, mut value) = match self {
                    $(Self::$variant(value) => (Some($tag), value.clone()),)+
                    Self::Other(value) => (None, value.clone()),
                };
                if let Some(tag) = tag {
                    value.as_object_mut().ok_or_else(|| S::Error::custom("union value must be an object"))?
                        .insert("type".into(), Value::String(tag.into()));
                }
                value.serialize(serializer)
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = Value::deserialize(deserializer)?;
                Ok(match value.get("type").and_then(Value::as_str) {
                    $(Some($tag) => Self::$variant(value),)+
                    _ => Self::Other(value),
                })
            }
        }
    };
}

open_tagged_union!(V2McpServer { Stdio => "stdio", Http => "http" });
open_tagged_union!(V2ReplayFrom { Start => "start" });
open_tagged_union!(V2Plan { Items => "items", Markdown => "markdown" });
open_tagged_union!(V2PermissionSubject { ToolCall => "tool_call", Command => "command" });
open_tagged_union!(V2AvailableCommand { Command => "command" });
open_tagged_union!(V2ToolCallContent { Content => "content", Diff => "diff", Terminal => "terminal", Session => "session" });

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct V2TerminalOutput {
    pub data: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2TerminalExitStatus {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signal: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct V2TerminalSize {
    pub cols: i64,
    pub rows: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2TerminalUpdate {
    pub terminal_id: String,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub command: Patch<String>,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub cwd: Patch<String>,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub output: Patch<V2TerminalOutput>,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub exit_status: Patch<V2TerminalExitStatus>,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub size: Patch<V2TerminalSize>,
    #[serde(default, skip_serializing_if = "Patch::is_unchanged")]
    pub capabilities: Patch<Value>,
    #[serde(rename = "_meta", default, skip_serializing_if = "Patch::is_unchanged")]
    pub meta: Patch<Value>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2TerminalOutputChunk {
    pub terminal_id: String,
    pub data: String,
    #[serde(rename = "_meta", default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2TerminalCancelRequest {
    pub session_id: String,
    pub terminal_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct V2ToolCallCancelRequest {
    pub session_id: String,
    pub tool_call_id: String,
}

#[cfg(test)]
mod tests {
    use super::{V2McpServer, V2ReplayFrom, V2SessionUpdate, V2StateUpdate, V2TerminalUpdate};
    use crate::patch::Patch;
    use serde_json::json;
    #[test]
    fn unknown_state_fields_and_updates_round_trip() {
        let state = json!({"state":"future_state", "future":42});
        let parsed: V2StateUpdate = serde_json::from_value(state.clone()).unwrap();
        assert_eq!(serde_json::to_value(parsed).unwrap(), state);
        let value = json!({"sessionUpdate":"future_update", "data":42});
        let update: V2SessionUpdate = serde_json::from_value(value.clone()).unwrap();
        assert!(matches!(update, V2SessionUpdate::Other(_)));
        assert_eq!(serde_json::to_value(update).unwrap(), value);
    }

    #[test]
    fn union_and_terminal_patch_round_trip() {
        let unknown = json!({"type":"future", "extra":42});
        let server: V2McpServer = serde_json::from_value(unknown.clone()).unwrap();
        assert!(matches!(server, V2McpServer::Other(_)));
        assert_eq!(serde_json::to_value(server).unwrap(), unknown);
        let start: V2ReplayFrom = serde_json::from_value(json!({"type":"start"})).unwrap();
        assert!(matches!(start, V2ReplayFrom::Start(_)));
        let terminal: V2TerminalUpdate = serde_json::from_value(json!({"terminalId":"t", "command": null, "size": {"cols":"invalid"}, "capabilities":{"cancel":{}}})).unwrap();
        assert_eq!(terminal.command, Patch::Clear);
        assert_eq!(terminal.size, Patch::Unchanged);
        assert!(matches!(terminal.capabilities, Patch::Set(_)));
    }
}
