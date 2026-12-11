//! ACP v1 transport over pre-negotiated, host-sandboxed client connections.

use std::{collections::HashMap, path::PathBuf, sync::Arc};

use noko_acp::{client::Client, wire::AcpError};
use serde_json::json;
use tokio_util::sync::CancellationToken;

use super::{HarnessId, HarnessTransport, SandboxCaps};
use crate::views::drone_inspector::RedactedText;

/// Adapter errors never include handoff content.
#[derive(Debug)]
pub enum AcpTransportError {
    MissingHarness,
    MissingSession,
    UnsupportedVersion,
    InvalidSessionResponse,
    SandboxTooPermissive,
    Protocol(AcpError),
}

/// A connection must already run under the host-enforced sandbox ceiling. ACP
/// itself does not apply the capability mask, so the host owns enforcement.
pub struct AcpTransport {
    clients: HashMap<HarnessId, (Arc<Client>, SandboxCaps)>,
    sessions: HashMap<(HarnessId, u64), String>,
    failed_sessions: Vec<(HarnessId, String)>,
    cwd: PathBuf,
    cancel: CancellationToken,
}

impl AcpTransport {
    #[must_use]
    pub fn new(cwd: PathBuf, cancel: CancellationToken) -> Self {
        Self {
            clients: HashMap::new(),
            sessions: HashMap::new(),
            failed_sessions: Vec::new(),
            cwd,
            cancel,
        }
    }

    /// Provider sessions allocated before a failed initial prompt, for host cleanup.
    #[must_use]
    pub fn failed_sessions(&self) -> &[(HarnessId, String)] {
        &self.failed_sessions
    }

    /// Register a pre-negotiated ACP v1 client in its enforced sandbox.
    pub fn register(
        &mut self,
        harness: HarnessId,
        client: Arc<Client>,
        enforced_caps: SandboxCaps,
    ) -> Result<(), AcpTransportError> {
        if client.version() != Some(1) {
            return Err(AcpTransportError::UnsupportedVersion);
        }
        self.clients.insert(harness, (client, enforced_caps));
        Ok(())
    }

    fn client(&self, harness: HarnessId) -> Result<&Client, AcpTransportError> {
        self.clients
            .get(&harness)
            .map(|(client, _)| client.as_ref())
            .ok_or(AcpTransportError::MissingHarness)
    }

    fn check_caps(
        &self,
        harness: HarnessId,
        requested: SandboxCaps,
    ) -> Result<(), AcpTransportError> {
        let (_, enforced) = self
            .clients
            .get(&harness)
            .ok_or(AcpTransportError::MissingHarness)?;
        if enforced.intersect(requested) != *enforced {
            return Err(AcpTransportError::SandboxTooPermissive);
        }
        Ok(())
    }

    async fn prompt(
        &self,
        harness: HarnessId,
        native_id: &str,
        text: &str,
    ) -> Result<(), AcpTransportError> {
        self.client(harness)?
            .connection()
            .call(
                &self.cancel,
                "session/prompt",
                json!({"sessionId": native_id, "prompt": [{"type": "text", "text": text}]}),
            )
            .await
            .map_err(AcpTransportError::Protocol)?;
        Ok(())
    }
}

impl HarnessTransport for AcpTransport {
    type Error = AcpTransportError;

    async fn reuse(
        &mut self,
        harness: HarnessId,
        session: u64,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        self.check_caps(harness, caps)?;
        self.client(harness)?;
        self.sessions
            .get(&(harness, session))
            .ok_or(AcpTransportError::MissingSession)?;
        Ok(())
    }

    async fn resume(
        &mut self,
        harness: HarnessId,
        session: u64,
        delta: &[(u64, RedactedText)],
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        self.check_caps(harness, caps)?;
        let native = self
            .sessions
            .get(&(harness, session))
            .ok_or(AcpTransportError::MissingSession)?;
        let text = delta
            .iter()
            .map(|(turn, text)| format!("Turn {turn}: {}", text.as_str()))
            .collect::<Vec<_>>()
            .join("\n");
        self.prompt(harness, native, &text).await
    }

    async fn fresh(
        &mut self,
        harness: HarnessId,
        session: u64,
        summary: &RedactedText,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        self.check_caps(harness, caps)?;
        let cwd = self
            .cwd
            .to_str()
            .filter(|_| self.cwd.is_absolute())
            .ok_or(AcpTransportError::InvalidSessionResponse)?;
        let result = self
            .client(harness)?
            .connection()
            .call(
                &self.cancel,
                "session/new",
                json!({"cwd": cwd, "mcpServers": []}),
            )
            .await
            .map_err(AcpTransportError::Protocol)?;
        let native = result
            .get("sessionId")
            .and_then(|id| id.as_str())
            .filter(|id| !id.is_empty())
            .ok_or(AcpTransportError::InvalidSessionResponse)?
            .to_owned();
        if let Err(error) = self.prompt(harness, &native, summary.as_str()).await {
            self.failed_sessions.push((harness, native));
            return Err(error);
        }
        self.sessions.insert((harness, session), native);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::delegator::{CanonicalText, CanonicalTurn, Delegator};
    use noko_acp::{
        client::ClientHandler,
        in_process::InProcess,
        server::{AgentFuture, Server, V1Agent},
    };
    use serde_json::Value;
    use std::sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    };

    struct Handler;
    impl ClientHandler for Handler {}
    #[derive(Default)]
    struct Agent(Mutex<Vec<(String, Value)>>, AtomicBool);
    impl V1Agent for Agent {
        fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
            Box::pin(async { Ok(json!({"agentCapabilities": {}})) })
        }
        fn request<'a>(
            &'a self,
            _: CancellationToken,
            method: &'a str,
            params: Value,
        ) -> AgentFuture<'a, Result<Value, AcpError>> {
            self.0.lock().unwrap().push((method.to_owned(), params));
            let fail = self.1.load(Ordering::Relaxed);
            Box::pin(async move {
                if fail && method != "session/new" {
                    return Err(AcpError::new(
                        noko_acp::wire::ErrorCode::InternalError,
                        "synthetic failure",
                    ));
                }
                if method == "session/new" {
                    Ok(json!({"sessionId": "native-opaque-42"}))
                } else {
                    Ok(json!({"stopReason": "end_turn"}))
                }
            })
        }
    }
    #[tokio::test]
    async fn protocol_handoff_uses_opaque_id_and_redacts() {
        let agent = Arc::new(Agent::default());
        let pair = InProcess::new(
            Arc::new(Server::new(Some(agent.clone()), None)),
            Arc::new(Handler),
            8,
            None,
        );
        let cancel = CancellationToken::new();
        pair.client
            .negotiate(
                &cancel,
                json!({"protocolVersion": 2}),
                Some(json!({"protocolVersion": 1})),
            )
            .await
            .unwrap();
        let client = Arc::new(pair.client);
        let caps = SandboxCaps {
            workspace_write: true,
            network: true,
            mutating_plugins: true,
        };
        let mut transport = AcpTransport::new(PathBuf::from("/tmp"), cancel);
        transport
            .register(HarnessId::Codex, client.clone(), caps)
            .unwrap();
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("synthetic-secret");
        let mut delegator = Delegator::new(HarnessId::Codex, 1, caps, caps);
        delegator.begin_turn().unwrap();
        delegator
            .finish_turn(
                CanonicalTurn::Text(CanonicalText::from_host("value synthetic-secret")),
                &redactor,
            )
            .unwrap();
        delegator
            .switch(HarnessId::Codex, caps, &redactor, &mut transport)
            .await
            .unwrap();
        {
            let calls = agent.0.lock().unwrap();
            assert_eq!(calls[0].0, "session/new");
            assert_eq!(calls[1].0, "session/prompt");
            assert_eq!(calls[1].1["sessionId"], "native-opaque-42");
            assert_eq!(calls[1].1["prompt"][0]["text"], "value [REDACTED]");
        }
        agent.1.store(true, Ordering::Relaxed);
        transport
            .register(HarnessId::Gemini, client.clone(), caps)
            .unwrap();
        assert!(matches!(
            delegator
                .switch(HarnessId::Gemini, caps, &redactor, &mut transport)
                .await,
            Err(crate::delegator::HandoffError::Transport(
                AcpTransportError::Protocol(_)
            ))
        ));
        assert!(delegator.binding(HarnessId::Gemini).is_none());
        assert_eq!(
            transport.failed_sessions(),
            &[(HarnessId::Gemini, "native-opaque-42".to_owned())]
        );
        let restricted = SandboxCaps {
            network: false,
            ..caps
        };
        assert!(matches!(
            transport.reuse(HarnessId::Codex, 1, restricted).await,
            Err(AcpTransportError::SandboxTooPermissive)
        ));
        client.close().await;
        pair.agent.conn.close().await;
    }

    #[tokio::test]
    async fn protocol_delta_contains_drone_reference_only() {
        let agent = Arc::new(Agent::default());
        let pair = InProcess::new(
            Arc::new(Server::new(Some(agent.clone()), None)),
            Arc::new(Handler),
            8,
            None,
        );
        let cancel = CancellationToken::new();
        pair.client
            .negotiate(
                &cancel,
                json!({"protocolVersion": 2}),
                Some(json!({"protocolVersion": 1})),
            )
            .await
            .unwrap();
        let client = Arc::new(pair.client);
        let caps = SandboxCaps::default();
        let mut transport = AcpTransport::new(PathBuf::from("/tmp"), cancel);
        transport
            .register(HarnessId::Codex, client.clone(), caps)
            .unwrap();
        transport
            .register(HarnessId::Gemini, client.clone(), caps)
            .unwrap();
        let redactor = noko_redact::Redactor::new();
        let mut delegator = Delegator::new(HarnessId::Codex, 1, caps, caps);
        delegator
            .switch(HarnessId::Codex, caps, &redactor, &mut transport)
            .await
            .unwrap();
        delegator
            .switch(HarnessId::Gemini, caps, &redactor, &mut transport)
            .await
            .unwrap();
        delegator.begin_turn().unwrap();
        delegator
            .finish_turn(
                CanonicalTurn::DroneOutputRef(
                    "00000000-0000-0000-0000-000000000042".parse().unwrap(),
                ),
                &redactor,
            )
            .unwrap();
        delegator
            .switch(HarnessId::Codex, caps, &redactor, &mut transport)
            .await
            .unwrap();
        {
            let calls = agent.0.lock().unwrap();
            let prompt = &calls.last().unwrap().1["prompt"][0]["text"];
            assert_eq!(
                prompt,
                "Turn 1: [drone output reference 00000000-0000-0000-0000-000000000042]"
            );
        }
        client.close().await;
        pair.agent.conn.close().await;
    }
}
