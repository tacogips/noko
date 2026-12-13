//! Codex app-server ingress framing and banner filtering.

use std::{
    io,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use noko_acp::{
    transport::{StreamTransport, Transport, TransportFuture},
    wire::{Dialect, WireMessage, parse_message},
};
use tokio::io::{AsyncRead, AsyncWrite};

/// Maximum size of a Codex app-server frame.
pub const MAX_CODEX_FRAME_BYTES: usize = 32 * 1024 * 1024;

/// Filters non-RPC output before it reaches the connection parser.
pub struct CodexIngressFilterTransport {
    inner: Arc<dyn Transport>,
    overflow: Arc<AtomicBool>,
}

impl CodexIngressFilterTransport {
    /// Wraps an existing transport and shares its overflow signal with the process owner.
    pub fn new(inner: Arc<dyn Transport>, overflow: Arc<AtomicBool>) -> Self {
        Self { inner, overflow }
    }

    /// Connects the process streams directly to the 32 MiB frame reader.
    pub fn from_streams<R, W>(reader: R, writer: W, overflow: Arc<AtomicBool>) -> Self
    where
        R: AsyncRead + Send + Unpin + 'static,
        W: AsyncWrite + Send + Unpin + 'static,
    {
        Self::new(
            Arc::new(StreamTransport::new(reader, writer, MAX_CODEX_FRAME_BYTES)),
            overflow,
        )
    }
}

impl Transport for CodexIngressFilterTransport {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            loop {
                match self.inner.read_line().await {
                    Err(error) => {
                        if error.kind() == io::ErrorKind::InvalidData {
                            self.overflow.store(true, Ordering::Release);
                        }
                        return Err(error);
                    }
                    Ok(Some(line)) => {
                        if matches!(
                            parse_message(Dialect::codex_app_server(), &line),
                            WireMessage::ReplyError { .. } | WireMessage::DropUnaddressedError
                        ) {
                            continue;
                        }
                        return Ok(Some(line));
                    }
                    Ok(None) => return Ok(None),
                }
            }
        })
    }

    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        self.inner.write_line(line)
    }

    fn close(&self) -> TransportFuture<'_, ()> {
        self.inner.close()
    }
}

/// Reads the raw subscription limits over the Codex app-server stdio protocol.
pub async fn read_rate_limits(
    executable: &str,
    env: &crate::core::EnvMap,
    clock: Arc<dyn noko_clock::Clock>,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, crate::core::AgentError> {
    use crate::{
        core::{AgentError, ChildEnvironment},
        driver::proc::{
            BoundedLineFramer, DEFAULT_KILL_GRACE, MAX_STREAM_LINE_BYTES, ProcessGroupGuard,
            READ_CHUNK_BYTES, StderrTail, spawn_piped_group, terminate_process_group,
        },
    };
    use noko_acp::conn::{AdmissionFuture, Conn, ConnHandler, Disposition, NotificationFuture};
    use noko_acp::wire::RequestId;
    use tokio::io::AsyncReadExt;
    use tokio_util::sync::CancellationToken;

    struct Handler;
    impl ConnHandler for Handler {
        fn on_request<'a>(
            &'a self,
            _: &'a RequestId,
            _: &'a str,
            _: serde_json::Value,
            _: CancellationToken,
        ) -> AdmissionFuture<'a> {
            Box::pin(async { Disposition::Unhandled })
        }
        fn on_notify<'a>(&'a self, _: &'a str, _: serde_json::Value) -> NotificationFuture<'a> {
            Box::pin(async {})
        }
    }

    if cancel.is_cancelled() {
        return Err(AgentError::Cancelled);
    }
    let (child, pgid) = spawn_piped_group(
        executable,
        &["app-server".into()],
        None,
        env,
        &ChildEnvironment::new(),
    )
    .map_err(|error| AgentError::Process(error.to_string()))?;
    let mut child = ProcessGroupGuard::new(child, pgid);
    let missing = |what: &str| AgentError::Transport {
        code: -32012,
        message: format!("missing {what}"),
        unknown_outcome: true,
    };
    let stdout = child
        .child_mut()
        .stdout
        .take()
        .ok_or_else(|| missing("stdout"))?;
    let stdin = child.stdin.take().ok_or_else(|| missing("stdin"))?;
    let mut stderr = child.stderr.take().ok_or_else(|| missing("stderr"))?;
    let overflow = Arc::new(AtomicBool::new(false));
    let transport = Arc::new(CodexIngressFilterTransport::from_streams(
        stdout, stdin, overflow,
    ));
    let conn = Conn::new(
        transport,
        Dialect::codex_app_server(),
        Arc::new(Handler),
        None,
    );
    let stderr_failure = CancellationToken::new();
    let stderr_signal = stderr_failure.clone();
    let stderr_task = tokio::spawn(async move {
        let mut framer = BoundedLineFramer::new(MAX_STREAM_LINE_BYTES);
        let mut tail = StderrTail::new();
        let redactor = noko_redact::Redactor::new();
        let mut buf = vec![0; READ_CHUNK_BYTES];
        loop {
            let n = match stderr.read(&mut buf).await {
                Ok(n) => n,
                Err(_) => {
                    stderr_signal.cancel();
                    break;
                }
            };
            if n == 0 {
                break;
            }
            match framer.push_chunk(&buf[..n]) {
                Ok(lines) => {
                    for line in lines {
                        tail.push(&line, &redactor);
                    }
                }
                Err(_) => {
                    stderr_signal.cancel();
                    break;
                }
            }
        }
    });
    async fn call(
        conn: &Conn,
        cancel: &CancellationToken,
        stderr_failure: &CancellationToken,
        method: &str,
        params: serde_json::Value,
    ) -> Result<serde_json::Value, AgentError> {
        let req_cancel = CancellationToken::new();
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(AgentError::Cancelled),
            _ = stderr_failure.cancelled() => Err(AgentError::Transport { code: -32012, message: "Codex stderr failure".into(), unknown_outcome: false }),
            reply = conn.call(&req_cancel, method, params) => reply.map_err(|error| AgentError::Transport { code: -32012, message: error.message, unknown_outcome: false }),
        }
    }
    let result = async {
        call(&conn, &cancel, &stderr_failure, "initialize", serde_json::json!({"clientInfo": {"name": "noko", "version": env!("CARGO_PKG_VERSION")}})).await?;
        conn.notify("initialized", serde_json::json!({})).map_err(|error| AgentError::Transport { code: -32012, message: error.message, unknown_outcome: false })?;
        call(&conn, &cancel, &stderr_failure, "account/rateLimits/read", serde_json::json!({})).await
    }.await;
    tokio::select! { _ = conn.close() => {}, _ = clock.sleep(DEFAULT_KILL_GRACE) => {} }
    if let Some(pgid) = pgid {
        terminate_process_group(pgid, DEFAULT_KILL_GRACE, clock.as_ref()).await;
    }
    let _ = child.kill().await;
    if child.wait().await.is_ok() {
        child.disarm();
    }
    stderr_task.abort();
    let _ = stderr_task.await;
    result
}
