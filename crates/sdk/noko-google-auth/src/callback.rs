//! Strict loopback callback validation.
use crate::error::CallbackError;
use noko_clock::Clock;
use noko_oauth::{CallbackRequest, LoopbackConfig, LoopbackListener};
use std::{
    collections::HashSet,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

/// The validated response to an authorization request.
#[derive(Debug, PartialEq, Eq)]
pub enum CallbackResult {
    Code(String),
    Error(String),
}

/// A bound loopback server that rejects invalid probes before responding successfully.
pub struct CallbackServer {
    listener: LoopbackListener,
    path: String,
    state: String,
}
impl CallbackServer {
    /// Bind a literal loopback address with a bounded request head.
    pub async fn bind(
        host: String,
        port: u16,
        path: String,
        state: String,
    ) -> Result<Self, CallbackError> {
        let listener = LoopbackListener::bind(LoopbackConfig {
            host,
            port,
            allow_non_loopback: false,
            max_request_bytes: 16_384,
        })
        .await
        .map_err(CallbackError::Listener)?;
        Ok(Self {
            listener,
            path,
            state,
        })
    }
    /// Returns the bound address.
    pub fn local_addr(&self) -> Result<std::net::SocketAddr, CallbackError> {
        self.listener.local_addr().map_err(CallbackError::Listener)
    }
    /// Accepts an expected callback, responding with 400 to at most 32 invalid probes.
    pub async fn accept(
        &self,
        clock: &dyn Clock,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<CallbackResult, CallbackError> {
        let deadline = Instant::now() + timeout;
        for _ in 0..32 {
            let (conn, request) = self
                .listener
                .accept_once(
                    clock,
                    deadline.saturating_duration_since(Instant::now()),
                    cancel.clone(),
                )
                .await
                .map_err(CallbackError::Listener)?;
            let result = request
                .ok()
                .and_then(|r| validate_callback(&r, &self.path, &self.state).ok());
            if let Some(result) = result {
                conn.respond(200, "text/plain", "Authentication complete.")
                    .await
                    .map_err(CallbackError::Listener)?;
                return Ok(result);
            }
            let _ = conn
                .respond(400, "text/plain", "Invalid authentication callback.")
                .await;
        }
        Err(CallbackError::TooManyProbes)
    }
}

/// Checks the path, unique allowed fields, state, issuer, and printable result.
pub fn validate_callback(
    request: &CallbackRequest,
    path: &str,
    state: &str,
) -> Result<CallbackResult, CallbackError> {
    if request.target.split('?').next() != Some(path) {
        return Err(CallbackError::Invalid);
    }
    let mut seen = HashSet::new();
    let (mut actual_state, mut code, mut error, mut issuer) = (None, None, None, None);
    for item in &request.query {
        if !matches!(
            item.key.as_str(),
            "state" | "code" | "error" | "iss" | "scope" | "authuser" | "prompt" | "hd"
        ) || !seen.insert(item.key.as_str())
        {
            return Err(CallbackError::Invalid);
        }
        let value = item.value.as_deref().ok_or(CallbackError::Invalid)?;
        let minimum = if item.key == "scope" { 32 } else { 33 };
        if value.len() > 8192 || !value.bytes().all(|b| (minimum..=126).contains(&b)) {
            return Err(CallbackError::Invalid);
        }
        match item.key.as_str() {
            "state" => actual_state = Some(value),
            "code" => code = Some(value),
            "error" => error = Some(value),
            "iss" => issuer = Some(value),
            _ => {}
        }
    }
    if actual_state != Some(state) || issuer.is_some_and(|v| v != "https://accounts.google.com") {
        return Err(CallbackError::Invalid);
    }
    match (code, error) {
        (Some(c), None) if !c.is_empty() => Ok(CallbackResult::Code(c.into())),
        (None, Some(e)) if !e.is_empty() => Ok(CallbackResult::Error(e.into())),
        _ => Err(CallbackError::Invalid),
    }
}
