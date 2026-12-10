//! Vendor-independent ACP agent and connection bridges.
mod permission;
mod session;
mod session_helpers;
mod stream;

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn invalid(message: &str) -> noko_acp::wire::AcpError {
        super::session_helpers::invalid(message)
    }
}

pub use permission::{ConnState, PermissionBridge};
pub use stream::StreamBridge;

use crate::{
    core::{AgentError, SessionConfig, Vendor},
    executor::Executor,
};
use noko_acp::{
    conn::{Conn, Disposition},
    server::{AgentFuture, V1Agent, V2Agent},
    wire::AcpError,
};
use noko_clock::Clock;
use serde_json::{Value, json};
use session::SessionEntry;
use std::{
    collections::HashMap,
    sync::{Arc, atomic::Ordering},
    time::Duration,
};
use tokio::sync::{Mutex, watch};
use tokio_util::sync::CancellationToken;

pub const V1_META_KEY: &str = "agentGateway";
pub const V2_META_KEY: &str = "io.github.tacogips/agentGateway";

#[derive(Clone)]
pub struct AgentConfig {
    pub default_vendor: Vendor,
    pub default_config: SessionConfig,
    pub permission_cancel_grace: Duration,
    /// Tool kinds explicitly granted by the trusted host.
    pub allowed_tool_kinds: std::collections::BTreeSet<String>,
}

#[derive(Clone)]
pub struct Agent {
    executor: Arc<dyn Executor>,
    clock: Arc<dyn Clock>,
    config: AgentConfig,
    conn: watch::Sender<Option<ConnState>>,
    sessions: Arc<Mutex<HashMap<String, Arc<SessionEntry>>>>,
    next_session: Arc<std::sync::atomic::AtomicU64>,
}
impl Agent {
    pub fn new(
        executor: Arc<dyn Executor>,
        clock: Arc<dyn Clock>,
        config: AgentConfig,
    ) -> Arc<Self> {
        let (conn, _) = watch::channel(None);
        Arc::new(Self {
            executor,
            clock,
            config,
            conn,
            sessions: Arc::new(Mutex::new(HashMap::new())),
            next_session: Arc::new(std::sync::atomic::AtomicU64::new(1)),
        })
    }
    pub fn attach_conn(&self, conn: Conn) {
        self.conn.send_replace(Some(ConnState::new(conn)));
    }
    pub fn is_permission_abandoned(&self) -> bool {
        self.conn
            .borrow()
            .as_ref()
            .is_some_and(|state| state.permission_abandoned.load(Ordering::Acquire))
    }
    pub async fn close(&self) -> Result<(), AgentError> {
        let entries: Vec<_> = self
            .sessions
            .lock()
            .await
            .drain()
            .map(|(_, entry)| entry)
            .collect();
        for entry in &entries {
            entry.cancel_all().await;
        }
        let mut first_error = None;
        for entry in entries {
            let mut lifecycle = entry.lifecycle.lock().await;
            if let Some(closing) = lifecycle.take() {
                let error = match closing.await {
                    Ok(Err(error)) => Some(error),
                    Err(error) => Some(AgentError::Internal(error.to_string())),
                    Ok(Ok(())) => None,
                };
                if let Some(error) = error
                    && (error.codex_home_kept().is_some() || first_error.is_none())
                {
                    first_error = Some(error);
                }
            }
            if entry.closed.load(Ordering::Acquire) {
                continue;
            }
            if let Err(error) = entry.session.lock().await.close().await
                && (error.codex_home_kept().is_some() || first_error.is_none())
            {
                first_error = Some(error);
            }
        }
        first_error.map_or(Ok(()), Err)
    }
    async fn connection(&self) -> Result<ConnState, AcpError> {
        let mut rx = self.conn.subscribe();
        loop {
            if let Some(state) = rx.borrow_and_update().clone() {
                return Ok(state);
            }
            rx.changed()
                .await
                .map_err(|_| session::internal("connection unavailable"))?;
        }
    }
}
impl V1Agent for Agent {
    fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"agentCapabilities":{"sessionCapabilities":{"list":true}}})) })
    }
    fn request<'a>(
        &'a self,
        cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move { self.request_impl(false, cancel, method, params).await })
    }
    fn notify<'a>(&'a self, method: &'a str, params: Value) -> AgentFuture<'a, ()> {
        Box::pin(async move {
            self.notify_impl(method, params).await;
        })
    }
}
impl V2Agent for Agent {
    fn initialize(&self, _: Value) -> AgentFuture<'_, Result<Value, AcpError>> {
        Box::pin(async { Ok(json!({"agentCapabilities":{"session":{"delete":true}}})) })
    }
    fn request<'a>(
        &'a self,
        cancel: CancellationToken,
        method: &'a str,
        params: Value,
    ) -> AgentFuture<'a, Result<Value, AcpError>> {
        Box::pin(async move { self.request_impl(true, cancel, method, params).await })
    }
    fn admit_prompt<'a>(
        &'a self,
        cancel: CancellationToken,
        params: Value,
    ) -> AgentFuture<'a, Disposition> {
        Box::pin(async move { self.admit_impl(cancel, params).await })
    }
    fn notify<'a>(&'a self, method: &'a str, params: Value) -> AgentFuture<'a, ()> {
        Box::pin(async move {
            self.notify_impl(method, params).await;
        })
    }
}
