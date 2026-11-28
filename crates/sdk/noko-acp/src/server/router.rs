//! Versioned server negotiation and request dispatch.
use std::{future::Future, path::Path, pin::Pin, sync::Arc};

use serde_json::{Value, json};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

use super::{NegotiationPhase, NegotiationResult, select_version};
use crate::{
    conn::{
        AdmissionFuture, Conn, ConnHandler, Disposition, HandlerError, LineObserver,
        NotificationFuture,
    },
    transport::Transport,
    wire::{AcpError, Dialect, ErrorCode, RequestId},
};

pub type AgentFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

fn unsupported(method: &str) -> AcpError {
    AcpError::new(
        ErrorCode::MethodNotFound,
        format!("method not found: {method}"),
    )
}
fn invalid(message: &str) -> AcpError {
    AcpError::new(ErrorCode::InvalidParams, message)
}

/// A v1 agent. Optional requests fail closed unless the implementation handles them.
pub trait V1Agent: Send + Sync {
    fn initialize(&self, params: Value) -> AgentFuture<'_, Result<Value, AcpError>>;
    fn request<'a>(
        &'a self,
        _cancel: CancellationToken,
        method: &'a str,
        _params: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move {
            if method == "authenticate" {
                Err(invalid("authentication is unsupported"))
            } else {
                Err(unsupported(method))
            }
        })
    }
    fn notify<'a>(&'a self, _method: &'a str, _params: Value) -> AgentFuture<'a, ()> {
        Box::pin(async {})
    }
}

/// A v2 agent. Submit admission executes on the ingress loop before later messages.
pub trait V2Agent: Send + Sync {
    fn initialize(&self, params: Value) -> AgentFuture<'_, Result<Value, AcpError>>;
    fn request<'a>(
        &'a self,
        _cancel: CancellationToken,
        method: &'a str,
        _params: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move { Err(unsupported(method)) })
    }
    fn admit_prompt<'a>(
        &'a self,
        _cancel: CancellationToken,
        _params: Value,
    ) -> AgentFuture<'a, Disposition> {
        Box::pin(async { Disposition::Reject(unsupported("session/prompt")) })
    }
    fn notify<'a>(&'a self, _method: &'a str, _params: Value) -> AgentFuture<'a, ()> {
        Box::pin(async {})
    }
}

#[derive(Default)]
struct State {
    phase: Option<NegotiationPhase>,
    capabilities: Value,
}

/// Per-connection router, preserving ingress admission order.
pub struct Server {
    v1: Option<Arc<dyn V1Agent>>,
    v2: Option<Arc<dyn V2Agent>>,
    state: Mutex<State>,
}
impl Server {
    #[must_use]
    pub fn new(v1: Option<Arc<dyn V1Agent>>, v2: Option<Arc<dyn V2Agent>>) -> Self {
        Self {
            v1,
            v2,
            state: Mutex::new(State::default()),
        }
    }
    fn hosted(&self) -> Vec<u16> {
        let mut versions = Vec::new();
        if self.v1.is_some() {
            versions.push(1);
        }
        if self.v2.is_some() {
            versions.push(2);
        }
        versions
    }
    async fn initialize(&self, params: Value) -> Disposition {
        let mut state = self.state.lock().await;
        let phase = state.phase.unwrap_or(NegotiationPhase::Uninitialized);
        if matches!(phase, NegotiationPhase::Locked(_)) {
            return Disposition::Reject(AcpError::new(
                ErrorCode::InvalidRequest,
                "connection already initialized",
            ));
        }
        let Some(requested) = params
            .get("protocolVersion")
            .and_then(Value::as_u64)
            .filter(|v| *v <= u64::from(u16::MAX))
        else {
            return Disposition::Reject(invalid("invalid protocolVersion"));
        };
        let hosted = self.hosted();
        let Some(selected) = select_version(&hosted, requested as u16) else {
            let mut error = AcpError::new(
                ErrorCode::UnsupportedVersion,
                "unsupported protocol version",
            );
            error.data = Some(json!({"requested":requested,"supported":hosted}));
            return Disposition::Reject(error);
        };
        let result = match (selected, &self.v1, &self.v2) {
            (1, Some(agent), _) => agent.initialize(params).await,
            (2, _, Some(agent)) => agent.initialize(params).await,
            _ => {
                return Disposition::Reject(AcpError::new(
                    ErrorCode::InternalError,
                    "agent unavailable",
                ));
            }
        };
        match result {
            Ok(mut response) => {
                let Some(object) = response.as_object_mut() else {
                    return Disposition::Reject(AcpError::new(
                        ErrorCode::InternalError,
                        "invalid initialize response",
                    ));
                };
                object.insert("protocolVersion".into(), json!(selected));
                state.capabilities = object
                    .get("agentCapabilities")
                    .cloned()
                    .unwrap_or(Value::Null);
                state.phase = Some(NegotiationPhase::Initialized(selected));
                Disposition::Respond(response)
            }
            Err(error) => Disposition::Reject(error),
        }
    }
}

fn advertised(caps: &Value, path: &[&str]) -> bool {
    path.iter()
        .try_fold(caps, |value, key| value.get(*key))
        .is_some_and(|value| !value.is_null() && value != &Value::Bool(false))
}
fn allowed(version: u16, method: &str, caps: &Value) -> bool {
    match method {
        "authenticate" | "session/set_model" => version == 1,
        "session/load" => version == 1 && advertised(caps, &["loadSession"]),
        "auth/login" | "auth/logout" => version == 2,
        "tool_call/cancel" => version == 2 && advertised(caps, &["toolCall", "cancel"]),
        "terminal/cancel" => version == 2 && advertised(caps, &["terminal", "cancel"]),
        "session/list" => version == 2 || advertised(caps, &["sessionCapabilities", "list"]),
        "session/delete" => version == 1 || advertised(caps, &["session", "delete"]),
        "session/new"
        | "session/resume"
        | "session/close"
        | "session/prompt"
        | "session/set_config_option" => true,
        _ => method.starts_with('_'),
    }
}
impl ConnHandler for Server {
    fn on_request<'a>(
        &'a self,
        _id: &'a RequestId,
        method: &'a str,
        params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a> {
        Box::pin(async move {
            if method == "initialize" {
                return self.initialize(params).await;
            }
            let (version, caps) = {
                let mut state = self.state.lock().await;
                let mut phase = state.phase.unwrap_or(NegotiationPhase::Uninitialized);
                let version = match phase.request() {
                    NegotiationResult::Dispatched(version) => version,
                    _ => {
                        return Disposition::Reject(AcpError::new(
                            ErrorCode::InvalidRequest,
                            "initialize required",
                        ));
                    }
                };
                state.phase = Some(phase);
                (version, state.capabilities.clone())
            };
            if !allowed(version, method, &caps) {
                return Disposition::Reject(unsupported(method));
            }
            if method == "session/new"
                && !params
                    .get("cwd")
                    .and_then(Value::as_str)
                    .is_some_and(|cwd| Path::new(cwd).is_absolute())
            {
                return Disposition::Reject(invalid("cwd must be absolute"));
            }
            if version == 2 && method == "session/prompt" {
                if let Some(key) = params.get("idempotencyKey")
                    && !key
                        .as_str()
                        .is_some_and(|key| (1..=255).contains(&key.chars().count()))
                {
                    return Disposition::Reject(invalid("invalid idempotency key"));
                }
                return match &self.v2 {
                    Some(agent) => agent.admit_prompt(cancel, params).await,
                    None => Disposition::Reject(AcpError::new(
                        ErrorCode::InternalError,
                        "agent unavailable",
                    )),
                };
            }
            let method = method.to_owned();
            match version {
                1 => {
                    let Some(agent) = self.v1.as_ref().cloned() else {
                        return Disposition::Reject(AcpError::new(
                            ErrorCode::InternalError,
                            "agent unavailable",
                        ));
                    };
                    Disposition::Run(Box::pin(async move {
                        agent
                            .request(cancel, &method, params)
                            .await
                            .map_err(HandlerError::Protocol)
                    }))
                }
                2 => {
                    let Some(agent) = self.v2.as_ref().cloned() else {
                        return Disposition::Reject(AcpError::new(
                            ErrorCode::InternalError,
                            "agent unavailable",
                        ));
                    };
                    Disposition::Run(Box::pin(async move {
                        agent
                            .request(cancel, &method, params)
                            .await
                            .map_err(HandlerError::Protocol)
                    }))
                }
                _ => Disposition::Reject(unsupported(&method)),
            }
        })
    }
    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a> {
        Box::pin(async move {
            let version = match self.state.lock().await.phase {
                Some(NegotiationPhase::Initialized(v) | NegotiationPhase::Locked(v)) => v,
                _ => return,
            };
            if method == "session/cancel" || method.starts_with('_') {
                match version {
                    1 => {
                        if let Some(agent) = &self.v1 {
                            agent.notify(method, params).await;
                        }
                    }
                    2 => {
                        if let Some(agent) = &self.v2 {
                            agent.notify(method, params).await;
                        }
                    }
                    _ => {}
                }
            }
        })
    }
}

/// Running agent-side connection.
pub struct AgentConn {
    pub conn: Conn,
}
impl AgentConn {
    #[must_use]
    pub fn new(
        transport: Arc<dyn Transport>,
        dialect: Dialect,
        server: Arc<Server>,
        observer: Option<Arc<dyn LineObserver>>,
    ) -> Self {
        Self {
            conn: Conn::new(transport, dialect, server, observer),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Agent;
    impl V1Agent for Agent {
        fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
            Box::pin(async { Ok(json!({"protocolVersion": 99, "agentCapabilities": {}})) })
        }
    }
    impl V2Agent for Agent {
        fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
            Box::pin(async { Ok(json!({"agentCapabilities": {}})) })
        }
        fn admit_prompt<'a>(
            &'a self,
            _: CancellationToken,
            _: Value,
        ) -> AgentFuture<'a, Disposition> {
            Box::pin(async { Disposition::Respond(json!({"messageId":"m"})) })
        }
    }
    async fn request(server: &Server, method: &str, params: Value) -> Disposition {
        server
            .on_request(&RequestId::Int(1), method, params, CancellationToken::new())
            .await
    }
    fn error_code(disposition: Disposition) -> i64 {
        match disposition {
            Disposition::Reject(error) => error.code,
            _ => panic!("expected rejection"),
        }
    }
    #[tokio::test]
    async fn negotiation_and_cross_version_gates() {
        let server = Server::new(Some(Arc::new(Agent)), Some(Arc::new(Agent)));
        assert_eq!(
            error_code(request(&server, "session/list", json!({})).await),
            -32600
        );
        assert_eq!(
            error_code(request(&server, "initialize", json!({"protocolVersion":0})).await),
            -32022
        );
        assert_eq!(
            error_code(request(&server, "initialize", json!({"protocolVersion":65536})).await),
            -32602
        );
        let result = request(&server, "initialize", json!({"protocolVersion":2})).await;
        assert!(matches!(result, Disposition::Respond(value) if value["protocolVersion"] == 2));
        let result = request(&server, "initialize", json!({"protocolVersion":1})).await;
        assert!(matches!(result, Disposition::Respond(value) if value["protocolVersion"] == 1));
        assert_eq!(
            error_code(request(&server, "auth/login", json!({})).await),
            -32601
        );
        assert_eq!(
            error_code(request(&server, "initialize", json!({"protocolVersion":2})).await),
            -32600
        );
    }
    #[tokio::test]
    async fn cwd_capabilities_and_inline_v2_prompt() {
        let server = Server::new(None, Some(Arc::new(Agent)));
        assert!(matches!(
            request(&server, "initialize", json!({"protocolVersion":2})).await,
            Disposition::Respond(_)
        ));
        assert_eq!(
            error_code(request(&server, "session/new", json!({"cwd":"relative"})).await),
            -32602
        );
        assert_eq!(
            error_code(request(&server, "tool_call/cancel", json!({})).await),
            -32601
        );
        assert_eq!(
            error_code(request(&server, "session/prompt", json!({"idempotencyKey":""})).await),
            -32602
        );
        assert!(
            matches!(request(&server, "session/prompt", json!({})).await, Disposition::Respond(value) if value["messageId"] == "m")
        );
    }
}
