//! In-process hosting of an ACP agent.

mod handler;

pub use handler::CancellingClientHandler;

use std::{
    future::{Future, poll_fn},
    path::PathBuf,
    sync::Arc,
    task::Poll,
    time::Duration,
};

use noko_acp::{
    client::{Client, ClientHandler},
    in_process::InProcess,
    server::Server,
    transport::TransportDecorator,
};
use noko_clock::Clock;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

use crate::{
    agent::{Agent, AgentConfig},
    core::{AgentError, CodexError, EnvMap, HomeKeptReason},
    executor::Executor,
};

/// Explicit dependencies and environment for an embedded host.
pub struct HostOptions {
    pub env: EnvMap,
    pub agent_config: AgentConfig,
    pub pipe_capacity: usize,
    pub clock: Arc<dyn Clock>,
    pub decorator: Option<Arc<dyn TransportDecorator>>,
}

impl HostOptions {
    /// Validates the environment supplied by callers of builder or FFI APIs.
    pub fn try_with_optional_env(env: Option<EnvMap>) -> Result<EnvMap, AgentError> {
        env.ok_or(AgentError::EnvNotProvided)
    }
}

#[derive(Clone)]
enum CloseOutcome {
    Ok,
    Timeout,
    HomeKept {
        dir: PathBuf,
        reason: HomeKeptReason,
    },
    Error(String),
}

impl CloseOutcome {
    fn result(&self) -> Result<(), AgentError> {
        match self {
            Self::Ok => Ok(()),
            Self::Timeout => Err(AgentError::CloseTimeout),
            Self::HomeKept { dir, reason } => Err(CodexError::HomeKept {
                dir: dir.clone(),
                reason: *reason,
            }
            .into()),
            Self::Error(message) => Err(AgentError::Internal(message.clone())),
        }
    }
}

/// An ACP client and agent connected in the same process.
pub struct Host {
    inproc: InProcess,
    agent: Arc<Agent>,
    clock: Arc<dyn Clock>,
    host_shutdown: CancellationToken,
    outcome: Mutex<Option<CloseOutcome>>,
}

impl Host {
    #[must_use]
    pub fn new(
        executor: Arc<dyn Executor>,
        handler: Arc<dyn ClientHandler>,
        options: HostOptions,
    ) -> Self {
        let mut config = options.agent_config;
        config.default_config.env = options.env;
        let agent = Agent::new(executor, Arc::clone(&options.clock), config);
        let server = Arc::new(Server::new(Some(agent.clone()), Some(agent.clone())));
        let host_shutdown = CancellationToken::new();
        let handler = Arc::new(CancellingClientHandler::new(handler, host_shutdown.clone()));
        let inproc = InProcess::new(
            server,
            handler,
            options.pipe_capacity,
            options.decorator.as_deref(),
        );
        agent.attach_conn(inproc.agent.conn.clone());
        Self {
            inproc,
            agent,
            clock: options.clock,
            host_shutdown,
            outcome: Mutex::new(None),
        }
    }

    #[must_use]
    pub fn client(&self) -> &Client {
        &self.inproc.client
    }

    /// Retrieves the live capability before starting the named session's prompt.
    pub async fn live_follow_up(
        &self,
        session_id: &str,
    ) -> Option<Arc<dyn crate::executor::LiveFollowUp>> {
        self.agent.live_follow_up(session_id).await
    }

    /// Cancels callbacks and closes both peers within one shared time budget.
    pub async fn close(&self, timeout: Duration) -> Result<(), AgentError> {
        let mut cached = self.outcome.lock().await;
        if let Some(outcome) = cached.as_ref() {
            return outcome.result();
        }
        let started = self.clock.now();
        self.host_shutdown.cancel();
        let mut timed_out = false;
        let mut agent_error = None;
        match self.with_budget(started, timeout, self.agent.close()).await {
            Some(Ok(())) => {}
            Some(Err(error)) => agent_error = Some(error),
            None => timed_out = true,
        }
        if timed_out || self.agent.is_permission_abandoned() {
            // Initiate closure without waiting ahead of the ordered client-close step.
            let _ = poll_once(self.inproc.agent.conn.close()).await;
        }
        if self
            .with_budget(started, timeout, self.inproc.client.close())
            .await
            .is_none()
        {
            timed_out = true;
        }
        if self
            .with_budget(started, timeout, self.inproc.agent.conn.close())
            .await
            .is_none()
        {
            timed_out = true;
        }
        if self
            .with_budget(started, timeout, self.inproc.client.close())
            .await
            .is_none()
        {
            timed_out = true;
        }
        let outcome = match agent_error {
            Some(AgentError::Codex(CodexError::HomeKept { dir, reason })) => {
                CloseOutcome::HomeKept { dir, reason }
            }
            _ if timed_out => CloseOutcome::Timeout,
            Some(error) => CloseOutcome::Error(error.to_string()),
            None => CloseOutcome::Ok,
        };
        let result = outcome.result();
        *cached = Some(outcome);
        result
    }

    async fn with_budget<T>(
        &self,
        started: noko_clock::InstantUtc,
        timeout: Duration,
        future: impl Future<Output = T>,
    ) -> Option<T> {
        let elapsed = self
            .clock
            .now()
            .signed_duration_since(started)
            .to_std()
            .unwrap_or_default();
        let remaining = timeout.saturating_sub(elapsed);
        if remaining.is_zero() {
            return poll_once(future).await;
        }
        tokio::pin!(future);
        tokio::select! {
            biased;
            result = &mut future => Some(result),
            () = self.clock.sleep(remaining) => None,
        }
    }
}

async fn poll_once<T>(future: impl Future<Output = T>) -> Option<T> {
    tokio::pin!(future);
    poll_fn(|cx| {
        Poll::Ready(match future.as_mut().poll(cx) {
            Poll::Ready(value) => Some(value),
            Poll::Pending => None,
        })
    })
    .await
}
