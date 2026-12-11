//! Strict newline-delimited pi RPC messages.
use crate::core::AgentError;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const FRAME_LIMIT: usize = 1024 * 1024;
pub const TEXT_LIMIT: usize = 4 * 1024 * 1024;

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Command<'a> {
    GetState {
        id: &'a str,
    },
    Prompt {
        id: &'a str,
        message: &'a str,
    },
    Abort {
        id: &'a str,
    },
    SetModel {
        id: &'a str,
        provider: &'a str,
        #[serde(rename = "modelId")]
        model_id: &'a str,
    },
    GetAvailableModels {
        id: &'a str,
    },
    ExtensionUiResponse {
        id: &'a str,
        cancelled: bool,
    },
}
#[derive(Debug, Deserialize)]
pub struct Response {
    pub id: Option<String>,
    pub command: String,
    pub success: bool,
    pub data: Option<Value>,
    pub error: Option<String>,
}
#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Event {
    MessageUpdate {
        #[serde(rename = "assistantMessageEvent")]
        assistant_message_event: AssistantEvent,
    },
    MessageEnd {
        message: Value,
    },
    AgentStart,
    AgentEnd {
        #[serde(default)]
        messages: Vec<Value>,
    },
    AgentSettled,
    ToolExecutionStart,
    ToolExecutionEnd,
    Error,
    AutoRetryStart,
    AutoRetryEnd {
        success: bool,
    },
    ExtensionUiRequest {
        id: String,
        method: String,
    },
    #[serde(other)]
    Unknown,
}
#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AssistantEvent {
    TextDelta {
        delta: String,
    },
    Error,
    #[serde(other)]
    Other,
}
#[derive(Debug)]
pub enum Frame {
    Response(Response),
    Event(Event),
}

fn protocol() -> AgentError {
    AgentError::Protocol {
        code: -32020,
        message: "invalid pi RPC frame".into(),
    }
}
/// Decode one strict LF frame, bounded before parsing; U+2028 and U+2029 are ordinary bytes.
pub async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Frame, AgentError> {
    let mut bytes = Vec::new();
    loop {
        let byte = reader
            .read_u8()
            .await
            .map_err(|_| AgentError::Process("pi RPC process exited unexpectedly".into()))?;
        if byte == b'\n' {
            break;
        }
        if bytes.len() == FRAME_LIMIT {
            return Err(protocol());
        }
        bytes.push(byte);
    }
    if bytes.last() == Some(&b'\r') {
        bytes.pop();
    }
    let value: Value = serde_json::from_slice(&bytes).map_err(|_| protocol())?;
    let kind = value
        .get("type")
        .and_then(Value::as_str)
        .ok_or_else(protocol)?;
    if kind == "response" {
        serde_json::from_value(value)
            .map(Frame::Response)
            .map_err(|_| protocol())
    } else {
        serde_json::from_value(value)
            .map(Frame::Event)
            .map_err(|_| protocol())
    }
}
pub async fn write_command<W: AsyncWrite + Unpin>(
    writer: &mut W,
    command: &Command<'_>,
) -> Result<(), AgentError> {
    let mut bytes = serde_json::to_vec(command).map_err(|_| protocol())?;
    bytes.push(b'\n');
    writer
        .write_all(&bytes)
        .await
        .map_err(|_| AgentError::Process("pi RPC stdin closed".into()))?;
    writer
        .flush()
        .await
        .map_err(|_| AgentError::Process("pi RPC stdin closed".into()))
}
