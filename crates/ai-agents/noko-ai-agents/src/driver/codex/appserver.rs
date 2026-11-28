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
