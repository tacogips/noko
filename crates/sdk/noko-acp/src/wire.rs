//! ACP JSON-RPC framing and message classification.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

pub const DEFAULT_MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
#[error("frame exceeds configured limit")]
pub struct FrameTooLarge;

#[derive(Debug)]
pub struct LineBuffer {
    max_frame_bytes: usize,
    buf: Vec<u8>,
    failed: bool,
}
impl Default for LineBuffer {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_FRAME_BYTES)
    }
}
impl LineBuffer {
    pub fn new(max_frame_bytes: usize) -> Self {
        Self {
            max_frame_bytes,
            buf: Vec::new(),
            failed: false,
        }
    }
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<Vec<u8>>, FrameTooLarge> {
        if self.failed {
            return Err(FrameTooLarge);
        }
        let mut frames = Vec::new();
        for &byte in bytes {
            if byte == b'\n' {
                if !self.buf.is_empty() {
                    frames.push(std::mem::take(&mut self.buf));
                }
            } else if self.buf.len() < self.max_frame_bytes {
                self.buf.push(byte);
            } else {
                self.failed = true;
                self.buf.clear();
                return Err(FrameTooLarge);
            }
        }
        Ok(frames)
    }
    pub fn flush(&mut self) -> Result<Vec<Vec<u8>>, FrameTooLarge> {
        if self.failed {
            return Err(FrameTooLarge);
        }
        if self.buf.is_empty() {
            Ok(Vec::new())
        } else {
            Ok(vec![std::mem::take(&mut self.buf)])
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Dialect {
    pub require_jsonrpc: bool,
    pub supports_cancel: bool,
}
impl Dialect {
    pub const fn acp() -> Self {
        Self {
            require_jsonrpc: true,
            supports_cancel: true,
        }
    }
    pub const fn codex_app_server() -> Self {
        Self {
            require_jsonrpc: false,
            supports_cancel: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RequestId {
    Int(i64),
    Str(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i64)]
pub enum ErrorCode {
    ParseError = -32700,
    InvalidRequest = -32600,
    MethodNotFound = -32601,
    InvalidParams = -32602,
    InternalError = -32603,
    AuthRequired = -32000,
    ResourceNotFound = -32002,
    UnsupportedVersion = -32022,
    RequestCancelled = -32800,
}
impl ErrorCode {
    pub const fn value(self) -> i64 {
        self as i64
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AcpError {
    pub code: i64,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}
impl AcpError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code: code.value(),
            message: message.into(),
            data: None,
        }
    }
}
#[derive(Debug, Clone, PartialEq)]
pub enum ResponseOutcome {
    Result(Option<Value>),
    Error(AcpError),
}
#[derive(Debug, Clone, PartialEq)]
pub enum WireMessage {
    Request {
        id: RequestId,
        method: String,
        params: Value,
    },
    Notification {
        method: String,
        params: Value,
    },
    Response {
        id: RequestId,
        outcome: ResponseOutcome,
    },
    ReplyError {
        id: Option<RequestId>,
        error: AcpError,
    },
    DropUnaddressedError,
}
fn reply(id: Option<RequestId>, code: ErrorCode, message: &str) -> WireMessage {
    WireMessage::ReplyError {
        id,
        error: AcpError::new(code, message),
    }
}
fn id_of(value: Option<&Value>) -> Option<RequestId> {
    match value {
        Some(Value::Number(n)) => n.as_i64().map(RequestId::Int),
        Some(Value::String(s)) => Some(RequestId::Str(s.clone())),
        _ => None,
    }
}

pub fn parse_message(dialect: Dialect, bytes: &[u8]) -> WireMessage {
    let Ok(value) = serde_json::from_slice::<Value>(bytes) else {
        return reply(None, ErrorCode::ParseError, "invalid JSON");
    };
    let object = match value {
        Value::Array(_) => {
            return reply(
                None,
                ErrorCode::InvalidRequest,
                "JSON-RPC batches are not supported",
            );
        }
        Value::Object(object) => object,
        _ => return reply(None, ErrorCode::InvalidRequest, "invalid request"),
    };
    if dialect.require_jsonrpc && object.get("jsonrpc") != Some(&json!("2.0")) {
        return reply(None, ErrorCode::InvalidRequest, "invalid JSON-RPC version");
    }
    let id = id_of(object.get("id"));
    match object.get("method") {
        Some(Value::String(method)) => {
            let params = match object.get("params") {
                None | Some(Value::Null) => Value::Object(Map::new()),
                Some(value @ (Value::Object(_) | Value::Array(_))) => value.clone(),
                _ => return reply(id, ErrorCode::InvalidRequest, "invalid params"),
            };
            match (object.contains_key("id"), id) {
                (false, _) => WireMessage::Notification {
                    method: method.clone(),
                    params,
                },
                (true, Some(id)) => WireMessage::Request {
                    id,
                    method: method.clone(),
                    params,
                },
                (true, None) => reply(None, ErrorCode::InvalidRequest, "invalid request id"),
            }
        }
        Some(_) => reply(None, ErrorCode::InvalidRequest, "invalid method"),
        None => match id {
            Some(id) => {
                let outcome = match object.get("error") {
                    Some(error) if !error.is_null() => ResponseOutcome::Error(
                        serde_json::from_value(error.clone()).unwrap_or_else(|_| {
                            AcpError::new(
                                ErrorCode::InternalError,
                                "peer returned a malformed error object",
                            )
                        }),
                    ),
                    _ => ResponseOutcome::Result(object.get("result").cloned()),
                };
                WireMessage::Response { id, outcome }
            }
            None if object.get("error").is_some_and(|e| !e.is_null()) => {
                WireMessage::DropUnaddressedError
            }
            None => reply(None, ErrorCode::InvalidRequest, "invalid response id"),
        },
    }
}
/// Encodes one frame without its newline.
///
/// Object keys come out sorted at every depth because `serde_json::Map` is a
/// `BTreeMap` (the `preserve_order` feature is not enabled).
pub fn encode_message(
    dialect: Dialect,
    message: &WireMessage,
) -> Result<Vec<u8>, serde_json::Error> {
    let mut obj = Map::new();
    if dialect.require_jsonrpc {
        obj.insert("jsonrpc".into(), json!("2.0"));
    }
    match message {
        WireMessage::Request { id, method, params } => {
            obj.insert("id".into(), serde_json::to_value(id)?);
            obj.insert("method".into(), json!(method));
            obj.insert("params".into(), params.clone());
        }
        WireMessage::Notification { method, params } => {
            obj.insert("method".into(), json!(method));
            obj.insert("params".into(), params.clone());
        }
        WireMessage::Response { id, outcome } => {
            obj.insert("id".into(), serde_json::to_value(id)?);
            match outcome {
                ResponseOutcome::Result(value) => {
                    if let Some(value) = value {
                        obj.insert("result".into(), value.clone());
                    }
                }
                ResponseOutcome::Error(error) => {
                    obj.insert("error".into(), serde_json::to_value(error)?);
                }
            }
        }
        WireMessage::ReplyError { id, error } => {
            obj.insert("id".into(), serde_json::to_value(id)?);
            obj.insert("error".into(), serde_json::to_value(error)?);
        }
        WireMessage::DropUnaddressedError => return serde_json::to_vec(&Value::Null),
    }
    serde_json::to_vec(&Value::Object(obj))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn precedence_and_ids() {
        let d = Dialect::acp();
        assert!(matches!(
            parse_message(d, br#"{"jsonrpc":"2.0","method":"x","id":null}"#),
            WireMessage::ReplyError {
                error: AcpError { code: -32600, .. },
                ..
            }
        ));
        assert!(matches!(
            parse_message(d, br#"{"jsonrpc":"2.0","error":{},"id":null}"#),
            WireMessage::DropUnaddressedError
        ));
        assert!(matches!(
            parse_message(d, br#"{"jsonrpc":"2.0","id":7.0,"method":"x"}"#),
            WireMessage::ReplyError { .. }
        ));
        assert_ne!(RequestId::Int(1), RequestId::Str("1".into()));
        assert!(matches!(
            parse_message(d, br#"{"jsonrpc":"2.0","id":1,"error":{},"result":1}"#),
            WireMessage::Response {
                outcome: ResponseOutcome::Error(AcpError { code: -32603, .. }),
                ..
            }
        ));
    }
    #[test]
    fn encoded_keys_are_sorted_at_every_depth() {
        let params = serde_json::from_str(r#"{"z":[{"b":1,"a":2}],"a":{"y":1,"x":2}}"#).unwrap();
        let message = WireMessage::Request {
            id: RequestId::Int(1),
            method: "m".into(),
            params,
        };
        assert_eq!(
            encode_message(Dialect::acp(), &message).unwrap(),
            br#"{"id":1,"jsonrpc":"2.0","method":"m","params":{"a":{"x":2,"y":1},"z":[{"a":2,"b":1}]}}"#
        );
    }
    #[test]
    fn lines_are_bounded_and_flush() {
        let mut b = LineBuffer::new(3);
        assert_eq!(b.feed(b"a\n\nb").unwrap(), vec![b"a".to_vec()]);
        assert_eq!(b.flush().unwrap(), vec![b"b".to_vec()]);
        assert!(b.feed(b"abcd").is_err());
        assert!(b.flush().is_err());
    }
}
