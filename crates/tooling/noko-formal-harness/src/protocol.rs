use serde::{Deserialize, Serialize};
use serde_json::Value;

/// An oracle invocation; arguments are a named JSON object.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OracleRequest {
    pub id: u64,
    pub module: String,
    #[serde(rename = "fn")]
    pub function: String,
    pub args: Value,
}

/// A successful or rejected oracle invocation.
#[derive(Debug, Clone, PartialEq)]
pub enum OracleReply {
    Ok { id: u64, result: Value },
    Err { id: u64, error: String },
}

impl OracleReply {
    pub fn id(&self) -> u64 {
        match self {
            Self::Ok { id, .. } | Self::Err { id, .. } => *id,
        }
    }
}

/// Failures in transport, configuration, and wire validation.
#[derive(Debug, thiserror::Error)]
pub enum OracleError {
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("invalid protocol: {0}")]
    Protocol(String),
    #[error("oracle request timed out")]
    Timeout,
    #[error("oracle process closed its output")]
    Eof,
    #[error("oracle process exited unsuccessfully: {0}")]
    Crash(std::process::ExitStatus),
    #[error("oracle reply id mismatch: expected {expected}, got {actual}")]
    IdMismatch { expected: u64, actual: u64 },
    #[error("worker is poisoned")]
    Poisoned,
    #[error("pool synchronization failed")]
    PoolPoisoned,
}

pub fn encode_request(request: &OracleRequest) -> Result<String, OracleError> {
    if !request.args.is_object() {
        return Err(OracleError::Protocol("arguments must be an object".into()));
    }
    let value = serde_json::to_value(request)?;
    Ok(crate::canon::canonical_json(&value))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReplyWire {
    id: u64,
    ok: bool,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    error: Option<String>,
}

pub fn decode_reply(line: &str) -> Result<OracleReply, OracleError> {
    // Value distinguishes a present null result from a missing field.
    let value: Value = serde_json::from_str(line)?;
    let wire: ReplyWire = serde_json::from_str(line)?;
    let object = value
        .as_object()
        .ok_or_else(|| OracleError::Protocol("reply must be an object".into()))?;
    match (
        wire.ok,
        object.len(),
        object.contains_key("result"),
        object.contains_key("error"),
    ) {
        (true, 3, true, false) => Ok(OracleReply::Ok {
            id: wire.id,
            result: object["result"].clone(),
        }),
        (false, 3, false, true) => Ok(OracleReply::Err {
            id: wire.id,
            error: wire
                .error
                .ok_or_else(|| OracleError::Protocol("error must be a string".into()))?,
        }),
        _ => {
            let _ = wire.result;
            Err(OracleError::Protocol("invalid reply fields".into()))
        }
    }
}
