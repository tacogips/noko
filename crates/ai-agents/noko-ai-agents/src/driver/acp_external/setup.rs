//! Session establishment: `initialize`, then a new or a resumed ACP session.

use std::path::Path;

use noko_acp::conn::Conn;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::{AcpBackend, rpc_error};
use crate::core::AgentError;

const SESSION_ID_LIMIT: usize = 1024;

/// What the host asks of a freshly launched agent.
pub(super) struct Request<'a> {
    pub backend: AcpBackend,
    pub cwd: &'a Path,
    pub model: Option<&'a str>,
    /// The conversation to load instead of starting one.
    pub resume: Option<&'a str>,
}

/// Whether `id` can name an ACP session.
pub(super) fn valid_session_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= SESSION_ID_LIMIT
}

/// Establish the session and apply the model selection, returning its id.
///
/// A resume never falls back to `session/new`: that would silently start an
/// unrelated conversation.
pub(super) async fn establish(conn: &Conn, request: Request<'_>) -> Result<String, AgentError> {
    let token = CancellationToken::new();
    let init = conn.call(&token, "initialize", json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "noko", "version": env!("CARGO_PKG_VERSION")}})).await.map_err(rpc_error)?;
    if init.get("protocolVersion").and_then(Value::as_u64) != Some(1) {
        return Err(AgentError::InvalidParams(
            "unsupported ACP protocol version".into(),
        ));
    }
    let (id, result) = match request.resume {
        Some(id) => {
            if init
                .pointer("/agentCapabilities/loadSession")
                .and_then(Value::as_bool)
                != Some(true)
            {
                return Err(AgentError::InvalidParams(
                    crate::core::RESUME_REFUSED_LOAD_SESSION.into(),
                ));
            }
            let result = conn
                .call(
                    &token,
                    "session/load",
                    json!({"sessionId": id, "cwd": request.cwd, "mcpServers": []}),
                )
                .await
                .map_err(rpc_error)?;
            if !result.is_object() && !result.is_null() {
                return Err(AgentError::Process(
                    "invalid ACP session load response".into(),
                ));
            }
            // The load response does not name the session.
            (id.to_owned(), result)
        }
        None => {
            let result = conn
                .call(
                    &token,
                    "session/new",
                    json!({"cwd": request.cwd, "mcpServers": []}),
                )
                .await
                .map_err(rpc_error)?;
            let id = result
                .get("sessionId")
                .and_then(Value::as_str)
                .filter(|id| valid_session_id(id))
                .ok_or_else(|| AgentError::Process("invalid ACP session id".into()))?
                .to_owned();
            (id, result)
        }
    };
    if let Some(model) = request.model {
        if model.trim().is_empty() {
            return Err(AgentError::InvalidParams("invalid ACP model".into()));
        }
        let backend = match request.backend {
            AcpBackend::Cursor => noko_modelcatalog::ExecutionBackend::CursorAcp,
            AcpBackend::Kiro => noko_modelcatalog::ExecutionBackend::KiroAcp,
            AcpBackend::OpenCode => noko_modelcatalog::ExecutionBackend::OpenCodeAcp,
            AcpBackend::Muse => noko_modelcatalog::ExecutionBackend::MuseAcp,
        };
        let model_selection = result.get("models").is_some_and(Value::is_object);
        if Some(model) != backend.acp_default_model() && model_selection {
            let response = conn
                .call(
                    &token,
                    "session/set_model",
                    json!({"sessionId": id, "modelId": model}),
                )
                .await
                .map_err(rpc_error)?;
            if !response.is_object() {
                return Err(AgentError::Process("invalid ACP model response".into()));
            }
        }
    }
    Ok(id)
}
